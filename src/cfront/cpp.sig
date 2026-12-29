//! C++ without Clang: zpm's front end (module `sig_cxx`) reads the file and makes functions of the
//! optimizer, the printers of C write them, zpm's assembler makes the object. cfront.sig has read
//! the options that C has too; this file reads those about headers, macros and the language.
//!
//! The front end has no allocator. It gets one block of memory with fixed parts for everything;
//! when one of them is full the file is read again with twice as much.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aro = @import("aro");
const cxx = @import("sig_cxx");
const opt = @import("sig_opt");
const cfront = @import("cfront.sig");
const Module = @import("Module.sig");
const Lower = @import("Lower.sig");
const x86_64 = @import("x86_64_text.sig");
const aarch64 = @import("aarch64_text.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;
const Job = cfront.Job;
const Error = cfront.Error;

/// Templates are read by functions that call each other: they may need much of it.
const stack_size = 256 << 20;

pub fn compile(job: *Job, x: *cfront.Flags) Error!void {
    if (builtin.single_threaded) return whole(job, x);
    var result: Error!void = {};
    const thread = std.Thread.spawn(.{ .stack_size = stack_size }, onThread, .{ job, x, &result }) catch |e|
        return job.fail("cannot start a thread for the C++ compiler: {t}", .{e});
    thread.join();
    return result;
}
fn onThread(job: *Job, x: *cfront.Flags, result: *Error!void) void {
    result.* = whole(job, x);
}

/// What the machine of the front end is called; null: it knows none like it.
fn targetOf(t: *const std.Target) ?cxx.target.Target {
    return .{
        .arch = switch (t.cpu.arch) {
            .x86_64 => .x86_64,
            .aarch64 => .aarch64,
            else => return null,
        },
        .os = switch (t.os.tag) {
            .linux => .linux,
            .macos => .macos,
            .windows => if (t.abi.isGnu()) .windows else return null,
            else => return null,
        },
        .libc = if (t.abi.isMusl()) .musl else .gnu,
    };
}

// The command line.

const Dep = struct {
    on: bool = false,
    /// Only the list, no object.
    alone: bool = false,
    system: bool = true,
    path: ?[]const u8 = null,
};

const Setup = struct {
    quote: std.ArrayList(cxx.pp.Dir) = .empty,
    dirs: std.ArrayList(cxx.pp.Dir) = .empty,
    /// Text in front of the source, behind the macros of the target.
    text: std.ArrayList(u8) = .empty,
    o: cxx.features.Options = .{},
    pic: bool = false,
    pie: bool = false,
    hidden: bool = false,
    /// Lines for a debugger; types and variables too.
    debug: bool = false,
    debug_types: bool = true,
    /// The assembler did not take the text.
    failed: bool = false,
    dep: Dep = .{},
};

fn setup(job: *Job, x: *const cfront.Flags) Error!Setup {
    const arena = job.arena;
    var s: Setup = .{};
    var own_headers = true;
    var system: std.ArrayList(cxx.pp.Dir) = .empty;
    var after: std.ArrayList(cxx.pp.Dir) = .empty;
    if (x.freestanding) try s.text.appendSlice(arena, "#undef __STDC_HOSTED__\n#define __STDC_HOSTED__ 0\n");
    if (x.o.optimize) try s.text.appendSlice(arena, "#define __OPTIMIZE__ 1\n");
    if (x.o.small) try s.text.appendSlice(arena, "#define __OPTIMIZE_SIZE__ 1\n");
    try processor(job, x, &s);
    const args = job.args;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        // Their words are not options of ours.
        if (eql(u8, arg, "-Xclang") or eql(u8, arg, "-Xclangas") or eql(u8, arg, "-target") or eql(u8, arg, "-x") or eql(u8, arg, "-MT") or eql(u8, arg, "-MQ") or eql(u8, arg, "-o") or cfront.any(arg, &cfront.two_words)) {
            i += 1;
            continue;
        }
        if (value(args, &i, "-isystem")) |dir| {
            try system.append(arena, .{ .path = dir, .system = true });
        } else if (value(args, &i, "-iquote")) |dir| {
            try s.quote.append(arena, .{ .path = dir });
        } else if (value(args, &i, "-idirafter")) |dir| {
            try after.append(arena, .{ .path = dir, .system = true });
        } else if (value(args, &i, "-include")) |file| {
            try s.text.print(arena, "#include \"{s}\"\n", .{file});
        } else if (cfront.anyStart(arg, &.{ "-imacros", "-iprefix", "-iwithprefix" })) {
            return job.fail("'{s}' is not supported for C++ without Clang", .{arg});
        } else if (cfront.anyStart(arg, &.{ "-iframework", "-isysroot", "-F" })) {
            // Frameworks are not looked for: a header from one is not found, and that is an error.
            if (eql(u8, arg, "-iframework") or eql(u8, arg, "-isysroot") or eql(u8, arg, "-F")) i += 1;
        } else if (value(args, &i, "-I")) |dir| {
            try s.dirs.append(arena, .{ .path = dir });
        } else if (value(args, &i, "-D")) |macro| {
            const end = std.mem.findScalar(u8, macro, '=') orelse macro.len;
            try s.text.print(arena, "#define {s} {s}\n", .{ macro[0..end], if (end == macro.len) "1" else macro[end + 1 ..] });
        } else if (value(args, &i, "-U")) |macro| {
            try s.text.print(arena, "#undef {s}\n", .{macro});
        } else if (eql(u8, arg, "-MF")) {
            i += 1;
            if (i < args.len) s.dep.path = args[i];
        } else if (cut(u8, arg, "-MF")) |path| {
            s.dep.path = path;
        } else if (eql(u8, arg, "-MD") or eql(u8, arg, "-MMD") or eql(u8, arg, "-M") or eql(u8, arg, "-MM")) {
            s.dep.on = true;
            s.dep.alone = arg[arg.len - 1] != 'D';
            s.dep.system = arg[2..].len == 0 or arg[2] != 'M';
        } else if (cut(u8, arg, "-std=")) |name| {
            s.o.standard = standard(name) orelse return job.fail("'{s}' is not supported: C++17 is the oldest", .{arg});
        } else if (eql(u8, arg, "-nostdinc")) {
            own_headers = false;
        } else if (cut(u8, arg, "-fno-")) |name| {
            try switch_(&s, name, false);
        } else if (cut(u8, arg, "-f")) |name| {
            if (cut(u8, name, "visibility=")) |v| {
                s.hidden = !eql(u8, v, "default");
            } else try switch_(&s, name, true);
        } else if (starts(u8, arg, "-g")) {
            const how = arg[2..];
            if (cfront.any(how, &.{ "0", "codeview", "no-codeview" })) {
                // CodeView is not written.
                s.debug = false;
            } else if (cfront.any(how, &.{ "1", "line-tables-only", "mlt" })) {
                s.debug = true;
                s.debug_types = false;
            } else if (cfront.any(how, &.{ "", "2", "3", "full" }) or cfront.anyStart(how, &.{ "gdb", "dwarf", "lldb" })) {
                s.debug = true;
                s.debug_types = true;
            }
        } else if (starts(u8, arg, "-dM") or starts(u8, arg, "-dD") or starts(u8, arg, "-dN")) return job.fail("'{s}' is not supported for C++ without Clang", .{arg});
    }
    try s.dirs.appendSlice(arena, system.items);
    try s.dirs.appendSlice(arena, after.items);
    if (own_headers) try s.dirs.append(arena, .{ .path = try std.fs.path.join(arena, &.{ job.lib_dir, "include" }), .system = true });
    if (!s.pic and !s.pie) try s.text.appendSlice(arena, "#undef __pic__\n#undef __PIC__\n");
    if (s.pie) try s.text.appendSlice(arena, "#define __pie__ 2\n#define __PIE__ 2\n");
    return s;
}
/// The word behind the option `name`, in the same or in the next argument.
fn value(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const rest = cut(u8, args[i.*], name) orelse return null;
    if (rest.len != 0) return rest;
    if (i.* + 1 == args.len) return null;
    i.* += 1;
    return args[i.*];
}
fn switch_(s: *Setup, name: []const u8, on: bool) Error!void {
    if (eql(u8, name, "exceptions") or eql(u8, name, "cxx-exceptions")) {
        s.o.exceptions = on;
    } else if (eql(u8, name, "rtti")) {
        s.o.rtti = on;
    } else if (eql(u8, name, "PIC") or eql(u8, name, "pic")) {
        s.pic = on;
    } else if (eql(u8, name, "PIE") or eql(u8, name, "pie")) {
        s.pie = on;
        s.pic = s.pic or on;
    } else if (eql(u8, name, "unsigned-char")) {
        s.o.char_unsigned = on;
    } else if (eql(u8, name, "signed-char")) {
        s.o.char_unsigned = !on;
    }
}
fn standard(name: []const u8) ?u8 {
    const year = cut(u8, name, "c++") orelse cut(u8, name, "gnu++") orelse return null;
    const Year = struct { []const u8, u8 };
    for ([_]Year{ .{ "17", 17 }, .{ "1z", 17 }, .{ "20", 20 }, .{ "2a", 20 }, .{ "23", 23 }, .{ "2b", 23 }, .{ "26", 26 }, .{ "2c", 26 } }) |y| if (eql(u8, year, y[0])) return y[1];
    return null;
}
/// The macros that say what the processor and the system have besides the basics.
fn processor(job: *Job, x: *const cfront.Flags, s: *Setup) Error!void {
    const arena = job.arena;
    const cpu = &x.cpu;
    const define = "#define {s} 1\n";
    if (cpu.arch == .x86_64) {
        const F = std.Target.x86.Feature;
        const Pair = struct { F, []const u8 };
        for ([_]Pair{
            .{ .sse3, "__SSE3__" },     .{ .ssse3, "__SSSE3__" },   .{ .sse4_1, "__SSE4_1__" }, .{ .sse4_2, "__SSE4_2__" },
            .{ .avx, "__AVX__" },       .{ .avx2, "__AVX2__" },     .{ .fma, "__FMA__" },       .{ .bmi, "__BMI__" },
            .{ .bmi2, "__BMI2__" },     .{ .popcnt, "__POPCNT__" }, .{ .lzcnt, "__LZCNT__" },   .{ .cx16, "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_16" },
        }) |p| if (cpu.has(.x86, p[0])) try s.text.print(arena, define, .{p[1]});
    } else {
        if (cpu.has(.aarch64, .lse)) try s.text.print(arena, define, .{"__ARM_FEATURE_ATOMICS"});
        if (cpu.has(.aarch64, .crc)) try s.text.print(arena, define, .{"__ARM_FEATURE_CRC32"});
    }
    if (job.target.os.tag == .macos) {
        const v = job.target.os.version_range.semver.min;
        const n = v.major * 10000 + v.minor * 100 + v.patch;
        try s.text.print(arena, "#define __ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__ {d}\n#define __ENVIRONMENT_OS_VERSION_MIN_REQUIRED__ {d}\n", .{ n, n });
    }
}

// Files.

const Files = struct {
    job: *Job,
    /// Lives as long as the compilation.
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
        const text: ?[]const u8 = Io.Dir.cwd().readFileAlloc(f.job.io, path, f.arena, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        try f.known.put(f.arena, try f.arena.dupe(u8, path), text);
        return text;
    }
};

// One file.

fn whole(job: *Job, x: *cfront.Flags) Error!void {
    const source = x.source orelse return job.fail("no input file", .{});
    const target = targetOf(job.target) orelse return job.fail("C++ for this target needs Clang", .{});
    var arena: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena.deinit();
    var s = try setup(job, x);
    const text = blk: {
        const buffer = try arena.allocator().alloc(u8, 1 << 17);
        var w: Io.Writer = .fixed(buffer);
        cxx.target.predefined(target, s.o, &w) catch return job.fail("the macros of the target do not fit", .{});
        break :blk try std.mem.concat(arena.allocator(), u8, &.{ w.buffered(), s.text.items });
    };
    var files: Files = .{ .job = job, .arena = arena.allocator() };
    // Eighths of what the front end thinks is plenty.
    var part: u64 = 1;
    while (part <= 16) {
        const size: usize = @intCast((part << 31) / 8);
        const mem = try job.gpa.alignedAlloc(u8, .@"16", size);
        defer job.gpa.free(mem);
        attempt(job, x, &s, .{ .source = source, .target = target, .predefined = text, .files = &files, .part = part }, mem) catch |e| switch (e) {
            error.NoSpace => {
                part *= 2;
                continue;
            },
            // Better no lines than no program.
            error.Failed => if (s.debug and s.failed) {
                s.debug = false;
                s.failed = false;
                const why = job.messages.pop().?;
                try job.messages.append(job.arena, .{
                    .kind = .warning,
                    .path = try job.arena.dupe(u8, source),
                    .text = try std.fmt.allocPrint(job.arena, "nothing for debuggers in this object: {s}", .{why.text}),
                });
                continue;
            } else return error.Failed,
            else => |k| return k,
        };
        return;
    }
    return job.fail("'{s}' is too large for the C++ compiler", .{source});
}

/// `caps` with `part` eighths of every number.
fn scaled(caps: anytype, part: u64) @TypeOf(caps) {
    var r = caps;
    inline for (comptime std.meta.fieldNames(@TypeOf(caps))) |name| {
        const f = &@field(r, name);
        if (@TypeOf(f.*) == u32) f.* = @intCast(@min(@max(1000, f.* * part / 8), std.math.maxInt(u32) / 4)) else f.* = scaled(f.*, part);
    }
    return r;
}

const Input = struct { source: []const u8, target: cxx.target.Target, predefined: []const u8, files: *Files, part: u64 };

fn attempt(job: *Job, x: *cfront.Flags, s: *Setup, in: Input, mem: []align(16) u8) (Error || error{NoSpace})!void {
    var a: cxx.base.Arena = .{ .mem = mem };
    var symbols: cxx.base.Symbols = cxx.base.Symbols.init(&a, @intCast(125_000 * in.part), @intCast(in.part << 23)) catch |e| return broken(job, e);
    var log: cxx.base.Log = cxx.base.Log.init(&a, 1000) catch |e| return broken(job, e);
    var pp: cxx.pp.Preprocessor = cxx.pp.Preprocessor.init(&a, &symbols, &log, .{ .ctx = in.files, .read = Files.read }, .{
        .quote_dirs = s.quote.items,
        .dirs = s.dirs.items,
        .predefined = in.predefined,
        .features = s.o,
    }, scaled(cxx.pp.Caps{}, in.part)) catch |e| return broken(job, e);
    pp.run(in.source) catch |e| if (e == error.NoSpace) return error.NoSpace;
    if (in.files.no_memory) return error.OutOfMemory;
    if (log.errors != 0) return report(job, &pp, &log);
    if (s.dep.on) {
        try dependencies(job, x, s, in.source, &pp);
        if (s.dep.alone) return;
    }
    if (x.emit == .preprocessed) {
        var text: Io.Writer.Allocating = .init(job.gpa);
        defer text.deinit();
        preprocessed(&pp, &text.writer) catch return error.OutOfMemory;
        return cfront.writeOut(job, x.output, text.written());
    }

    var u: cxx.unit.Unit = cxx.unit.Unit.init(&a, &symbols, &log, in.target, s.o, pp.out.slice(), scaled(cxx.unit.Caps{}, in.part)) catch |e| return broken(job, e);
    var p: cxx.parser.Parser = cxx.parser.Parser.init(&a, &u) catch |e| return broken(job, e);
    cxx.decl.translationUnit(&p) catch |e| if (e == error.NoSpace) return error.NoSpace;
    if (log.errors != 0) return report(job, &pp, &log);
    return generate(job, x, s, in, &a, &p, &pp);
}
fn broken(job: *Job, e: anyerror) (Error || error{NoSpace}) {
    return if (e == error.NoSpace) error.NoSpace else job.fail("the C++ compiler cannot start: {t}", .{e});
}

/// What the front end has to say; there is an error in it.
fn report(job: *Job, pp: *const cxx.pp.Preprocessor, log: *const cxx.base.Log) Error {
    for (log.list.slice()) |m| {
        var text: Io.Writer.Allocating = .init(job.arena);
        cxx.base.Log.write(m, pp.symbols, &text.writer) catch return error.OutOfMemory;
        const at = pp.where(m.loc);
        try job.messages.append(job.arena, .{
            .kind = switch (m.severity) {
                .err => .@"error",
                .warning => .warning,
                .note => .note,
            },
            .path = try job.arena.dupe(u8, at.path),
            .line = at.line,
            .column = at.column,
            .text = text.written(),
        });
    }
    for (job.messages.items) |m| if (m.kind == .@"error") return error.Failed;
    return job.fail("compilation failed", .{});
}

/// The tokens as text, with lines like those of the source.
fn preprocessed(pp: *const cxx.pp.Preprocessor, w: *Io.Writer) Io.Writer.Error!void {
    var path: []const u8 = "";
    var line: u32 = 0;
    var word = false;
    var glued = false;
    for (pp.out.slice()) |t| {
        if (t.kind == .eof) break;
        const spelled = if (t.sym == cxx.base.none) t.kind.punct() else pp.symbols.text(t.sym);
        const is_word = spelled.len != 0 and (std.ascii.isAlphanumeric(spelled[0]) or spelled[0] == '_' or spelled[0] == '"' or spelled[0] == '\'' or spelled[0] >= 0x80);
        if (t.flags.bol) {
            const at = pp.where(t.loc);
            if (!eql(u8, at.path, path) or at.line < line or at.line > line + 8) {
                try w.print("\n# {d} \"", .{at.line});
                for (at.path) |c| {
                    if (c == '\\' or c == '"') try w.writeByte('\\');
                    try w.writeByte(c);
                }
                try w.writeAll("\"\n");
            } else for (line..at.line) |_| try w.writeByte('\n');
            path = at.path;
            line = at.line;
        } else if (t.flags.space or (word == is_word and !glued)) try w.writeByte(' ');
        try w.writeAll(spelled);
        word = is_word;
        glued = t.flags.glued;
    }
    try w.writeByte('\n');
}

/// The files that were read, as a rule of make.
fn dependencies(job: *Job, x: *const cfront.Flags, s: *const Setup, source: []const u8, pp: *const cxx.pp.Preprocessor) Error!void {
    var text: Io.Writer.Allocating = .init(job.gpa);
    defer text.deinit();
    const w = &text.writer;
    const object = x.output orelse try std.fmt.allocPrint(job.arena, "{s}.o", .{std.fs.path.stem(source)});
    if (x.dep_target) |t| w.writeAll(t) catch return error.OutOfMemory else escaped(w, object) catch return error.OutOfMemory;
    w.writeAll(":") catch return error.OutOfMemory;
    var seen: std.array_hash_map.String(void) = .empty;
    defer seen.deinit(job.gpa);
    for (pp.files.slice()) |*f| {
        const path = pp.symbols.text(f.path);
        if (eql(u8, path, "<built-in>") or (f.system and !s.dep.system)) continue;
        if ((try seen.getOrPut(job.gpa, path)).found_existing) continue;
        w.writeAll(" \\\n  ") catch return error.OutOfMemory;
        escaped(w, path) catch return error.OutOfMemory;
    }
    w.writeAll("\n") catch return error.OutOfMemory;
    if (s.dep.alone and s.dep.path == null) return cfront.writeOut(job, x.output, text.written());
    const path = s.dep.path orelse blk: {
        const dot = object.len - std.fs.path.extension(object).len;
        break :blk try std.fmt.allocPrint(job.arena, "{s}.d", .{object[0..dot]});
    };
    return cfront.writeOut(job, path, text.written());
}
fn escaped(w: *Io.Writer, path: []const u8) Io.Writer.Error!void {
    for (path) |c| switch (c) {
        ' ', '#' => try w.print("\\{c}", .{c}),
        '$' => try w.writeAll("$$"),
        else => try w.writeByte(c),
    };
}

// The object.

fn generate(job: *Job, x: *cfront.Flags, s: *Setup, in: Input, a: *cxx.base.Arena, p: *cxx.parser.Parser, pp: *const cxx.pp.Preprocessor) (Error || error{NoSpace})!void {
    const t = job.target;
    const o = &x.o;
    var arena: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena.deinit();
    // The printers of functions know the module of a C file. They ask it only for what is filled
    // in here: neither its tree nor Aro's compilation.
    var c: Module = .{
        .gpa = job.gpa,
        .arena = arena.allocator(),
        .tree = undefined,
        .comp = undefined,
        .arch = cfront.archOf(t),
        .format = switch (t.ofmt) {
            .coff => .coff,
            .macho => .macho,
            else => .elf,
        },
        .abi = cfront.abiOf(t),
        .features = cfront.features(&x.cpu),
        .lse = x.cpu.arch == .aarch64 and x.cpu.has(.aarch64, .lse),
        .o = o.*,
        .main_path = in.source,
        .out = .init(job.gpa),
    };
    defer c.deinit();
    c.o.pic = s.pic and !s.pie;
    c.o.pie = s.pie;
    c.o.visibility = if (s.hidden) .hidden else .default;
    c.o.debug_lines = s.debug;
    var lines: Lines = .{ .pp = pp, .c = &c, .arena = arena.allocator() };
    c.paths = &lines.paths;
    // Without the tables an exception goes nowhere.
    if (s.o.exceptions) c.o.unwind_tables = true;
    const mem = try job.gpa.alignedAlloc(u8, .@"16", 64 << 20);
    defer job.gpa.free(mem);
    var m: cxx.module.Module = cxx.module.Module.init(a, p, .{
        .o = .{
            .pic = c.o.pic,
            .pie = c.o.pie,
            .optimize = o.optimize,
            .small = o.small,
            .function_sections = o.function_sections,
            .data_sections = o.data_sections,
            .omit_frame_pointer = o.omit_frame_pointer,
            .unwind_tables = c.o.unwind_tables,
            .trap_undefined = o.trap_undefined,
            .wrapv = o.wrapv,
            .strict_align = o.strict_align,
            .hidden = s.hidden,
            .debug_lines = s.debug,
        },
        .debug = if (s.debug) .{ .types = s.debug_types, .ctx = &lines, .place = Lines.place } else null,
        .features = c.features,
        .lse = c.lse,
        .out = &c.out.writer,
        .mem = mem,
        .path = in.source,
        .caps = scaled(cxx.module.Caps{}, in.part),
    }) catch |e| return broken(job, e);
    var b: Backend = .{ .c = &c, .lines = &lines };
    m.run(&b) catch |e| {
        if (b.no_memory or lines.no_memory) return error.OutOfMemory;
        switch (e) {
            error.NoSpace => return error.NoSpace,
            error.Unsupported => return job.fail("the code generator cannot compile '{s}' yet", .{in.source}),
            error.Invalid => return report(job, pp, p.u.log),
        }
    };
    m.finishText() catch |e| return switch (e) {
        error.NoSpace => if (lines.no_memory) error.OutOfMemory else error.NoSpace,
        error.Unsupported => job.fail("the code generator cannot compile '{s}' yet", .{in.source}),
        error.Invalid => report(job, pp, p.u.log),
    };
    const text = c.out.written();
    if (x.emit == .assembly) return cfront.writeOut(job, x.output, text);
    return cfront.assembleTo(job, x, text, null) catch |e| {
        if (e == error.Failed) s.failed = true;
        return e;
    };
}

/// Files and lines of positions, for `.loc` and the entries of variables.
const Lines = struct {
    pp: *const cxx.pp.Preprocessor,
    c: *Module,
    arena: Allocator,
    /// Where the lines of a text begin, by its address.
    starts: std.AutoHashMapUnmanaged(usize, []const u32) = .empty,
    /// The name of a file to its number here, which is that in `paths`.
    known: std.AutoHashMapUnmanaged(cxx.base.Sym, u32) = .empty,
    paths: std.ArrayList([]const u8) = .empty,
    no_memory: bool = false,

    const At = struct { file: aro.Source.Id, line: u32 };

    fn find(x: *Lines, loc: u32) error{OutOfMemory}!?At {
        const f = x.pp.fileAt(loc) orelse return null;
        const at: usize = loc - f.base;
        const name = x.pp.symbols.text(f.name);
        if (at > f.src.len or eql(u8, name, "<built-in>")) return null;
        const e = try x.starts.getOrPut(x.arena, @intFromPtr(f.src.ptr));
        if (!e.found_existing) {
            var list: std.ArrayList(u32) = .empty;
            try list.append(x.arena, 0);
            for (f.src, 1..) |ch, i| if (ch == '\n') try list.append(x.arena, @intCast(i));
            e.value_ptr.* = list.items;
        }
        // The last line that begins there or before.
        var lo: usize = 0;
        var hi = e.value_ptr.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (e.value_ptr.*[mid] <= at) lo = mid + 1 else hi = mid;
        }
        const line = @as(i64, @intCast(lo)) + f.line_delta;
        if (line <= 0) return null;
        const n = try x.known.getOrPut(x.arena, f.name);
        if (!n.found_existing) {
            n.value_ptr.* = @intCast(x.paths.items.len);
            try x.paths.append(x.arena, try x.arena.dupe(u8, name));
        }
        return .{ .file = @bitCast(n.value_ptr.*), .line = @intCast(line) };
    }
    /// For debug.sig.
    fn place(ctx: *anyopaque, loc: u32) cxx.module.Error!?cxx.debug.Place {
        const x: *Lines = @ptrCast(@alignCast(ctx));
        const at = (x.find(loc) catch {
            x.no_memory = true;
            return error.NoSpace;
        }) orelse return null;
        const n = x.c.fileNumber(at.file) catch {
            x.no_memory = true;
            return error.NoSpace;
        };
        return .{ .file = n, .line = at.line };
    }
};

const Backend = struct {
    c: *Module,
    lines: *Lines,
    no_memory: bool = false,

    pub fn object(_: *Backend, m: *cxx.module.Module, x: *const cxx.module.Object) cxx.module.Error!void {
        return m.writeObject(x);
    }
    pub fn function(b: *Backend, l: *cxx.lower.Lower, s: *opt.ir.Scratch) cxx.module.Error!void {
        return b.write(l, s) catch |e| switch (e) {
            error.OutOfMemory => {
                b.no_memory = true;
                return error.Invalid;
            },
            // Only Lower.sig reports.
            error.Reported => error.Unsupported,
            error.NoSpace => error.NoSpace,
            error.Unsupported => error.Unsupported,
            error.Invalid => error.Invalid,
        };
    }
    fn write(b: *Backend, l: *cxx.lower.Lower, s: *opt.ir.Scratch) (Module.Error || error{Invalid})!void {
        const c = b.c;
        const from = l.g;
        // Both have the same numbers for symbols.
        for (l.m.syms.items[c.syms.items.len..l.m.syms.len]) |y| {
            _ = try c.addSym(.{
                .kind = switch (y.kind) {
                    .direct => .direct,
                    .indirect => .indirect,
                    .blob => .blob,
                },
                .text = y.text,
            });
        }
        var g: Module.Global = .{
            .name = from.name,
            .link = from.link,
            .kind = .function,
            .qt = undefined,
            .static = from.isLocal(),
            .used = from.used,
            .weak = from.binding == .weak,
            .selectany = from.selectany,
            .dllexport = from.dllexport,
            .visibility = switch (from.visibility) {
                .hidden => .hidden,
                .protected => .protected,
                .none, .default => .default,
            },
            .section = from.section,
            .alignment = from.alignment,
            .tok = 0,
        };
        var to: Lower = .{
            .m = c,
            .tree = undefined,
            .comp = undefined,
            .arena = undefined,
            .f = l.f,
            .g = &g,
            .abi = l.abi,
            .ret_qt = undefined,
            .va = .{ .on = l.va.on },
            .dynamic = l.dynamic,
            .touched_gp = l.touched_gp,
            .touched_sse = l.touched_sse,
        };
        defer to.locs.deinit(c.gpa);
        // A function may be made again: then nothing of this one stays.
        const files = c.files.count();
        const ranges = c.ranges.items.len;
        errdefer {
            c.files.shrinkRetainingCapacity(files);
            c.ranges.shrinkRetainingCapacity(ranges);
        }
        if (c.o.debug_lines) try b.locate(l, &to);
        const w = &c.out.writer;
        const start = w.end;
        var table: Table = .{ .l = l };
        var pads: Lower.Pads = .{ .head = "", .ctx = &table, .table = Table.write };
        defer pads.calls.deinit(c.gpa);
        if (cxx.landing.isNeeded(l)) {
            table.label = try cxx.landing.labelFor(l);
            pads.head = try cxx.landing.head(l, table.label);
            to.pads = &pads;
        }
        if (c.arch == .x86_64) try x86_64.write(&to, s) else try aarch64.write(&to, s);
        if (from.selectany and c.format == .elf and from.section == null) try b.group(l, start);
        if (l.m.debug) |*d| {
            const r = c.ranges.items[ranges];
            try d.function(l, r.start, r.end, to.below);
        }
    }
    /// Puts the line of its place in the source into every instruction, as the printers want it.
    fn locate(b: *Backend, l: *cxx.lower.Lower, to: *Lower) Module.Error!void {
        const gpa = b.c.gpa;
        var known: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer known.deinit(gpa);
        var by_line: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer by_line.deinit(gpa);
        for (l.f.insts[0..l.f.n]) |*i| {
            if (i.loc == 0) continue;
            i.loc = try b.lineOf(i.loc, to, &known, &by_line);
        }
        if (l.g.decl != cxx.base.none) to.first_loc = try b.lineOf(l.u.decl(l.g.decl).loc, to, &known, &by_line);
    }
    /// One more than an index in `locs`; 0: it is in no file.
    fn lineOf(b: *Backend, loc: u32, to: *Lower, known: *std.AutoHashMapUnmanaged(u32, u32), by_line: *std.AutoHashMapUnmanaged(u64, u32)) Module.Error!u32 {
        const gpa = b.c.gpa;
        const e = try known.getOrPut(gpa, loc);
        if (e.found_existing) return e.value_ptr.*;
        e.value_ptr.* = 0;
        const at = try b.lines.find(loc) orelse return 0;
        const n = try by_line.getOrPut(gpa, (@as(u64, @as(u32, @bitCast(at.file))) << 32) | at.line);
        if (!n.found_existing) {
            try to.locs.append(gpa, .{ .file = at.file, .line = at.line });
            n.value_ptr.* = @intCast(to.locs.items.len);
        }
        e.value_ptr.* = n.value_ptr.*;
        return n.value_ptr.*;
    }
    /// Gives the function whose text begins at `start` a section of its own that others may have too.
    fn group(b: *Backend, l: *cxx.lower.Lower, start: usize) Module.Error!void {
        const c = b.c;
        const w = &c.out.writer;
        // C has no functions that every file may have: on ELF they go to a group of sections, of
        // which the linker keeps one. The text begins with the line for its section.
        const old = try c.gpa.dupe(u8, w.buffered()[start..]);
        defer c.gpa.free(old);
        const line = std.mem.findScalar(u8, old, '\n') orelse return error.Unsupported;
        if (!starts(u8, old, "\t.section ")) return error.Unsupported;
        w.end = start;
        l.m.section("", .text, l.m.o.function_sections, l.g.link) catch |e| return if (e == error.NoSpace) error.NoSpace else error.Unsupported;
        w.writeAll(old[line + 1 ..]) catch return error.OutOfMemory;
    }
};

/// What the unwinder reads about a function.
const Table = struct {
    l: *cxx.lower.Lower,
    label: []const u8 = "",

    fn write(ctx: *anyopaque, x: *const Lower.Pads) Module.Error!void {
        const t: *Table = @ptrCast(@alignCast(ctx));
        cxx.landing.write(t.l, t.label, x.calls.items, x.number, x.first, x.last) catch |e| return switch (e) {
            error.NoSpace => error.NoSpace,
            error.Unsupported, error.Invalid => error.Unsupported,
        };
    }
};

// Tests.

test "standards" {
    try std.testing.expectEqual(@as(?u8, 26), standard("c++26"));
    try std.testing.expectEqual(@as(?u8, 20), standard("gnu++2a"));
    try std.testing.expectEqual(@as(?u8, null), standard("c++14"));
}

test "more room for everything" {
    const caps = scaled(cxx.unit.Caps{}, 16);
    try std.testing.expectEqual(2 * (cxx.unit.Caps{}).trees, caps.trees);
    try std.testing.expectEqual(2 * (cxx.unit.Caps{}).types.types, caps.types.types);
}

/// What `source` becomes with these options, as text; the messages when it cannot.
fn testText(arena: Allocator, source: []const u8, triple: []const u8, extra: []const []const u8) ![]const u8 {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.cpp", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "head er.h", .data = "#define TWO 2\n" });
    const dir = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}", .{&tmp.sub_path});
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var diags: std.sig.system.ResolveTargetDiagnostics = .none;
    const query: std.Target.Query = try .parse(.{ .arch_os_abi = triple });
    const target = try std.sig.system.resolveTargetQuery(io, arena, query, &diags);
    var j: Job = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = io,
        .environ_map = &env,
        .target = &target,
        .lib_dir = "lib",
        .language = .cpp,
        .args = try std.mem.concat(arena, []const u8, &.{ &.{ try std.fmt.allocPrint(arena, "{s}/a.cpp", .{dir}), "-nostdinc", "-MD", "-MF", try std.fmt.allocPrint(arena, "{s}/a.d", .{dir}), "-o", try std.fmt.allocPrint(arena, "{s}/out", .{dir}) }, extra }),
    };
    cfront.compile(&j) catch |e| {
        for (j.messages.items) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
        return e;
    };
    const list = try tmp.dir.readFileAlloc(io, "a.d", arena, .unlimited);
    try std.testing.expect(std.mem.find(u8, list, "a.cpp") != null);
    return tmp.dir.readFileAlloc(io, "out", arena, .unlimited);
}

const test_source =
    \\#include "head er.h"
    \\struct A { virtual int f() { return TWO; } virtual ~A(); int n = NUMBER; };
    \\A::~A() {}
    \\template <class T> T twice(T x) { return x + x; }
    \\int run(A &a) { return twice(a.f()) + a.n; }
;

test "C++ as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-linux-gnu" }) |triple| {
        const text = try testText(arena.allocator(), test_source, triple, &.{ "-S", "-O2", "-DNUMBER=3" });
        for ([_][]const u8{ "_ZTV1A:", "_ZTI1A:", "_ZTS1A:", "_Z3runR1A:", "_ZN1AD0Ev:", "\t.section .text._ZN1A1fEv,\"axG\",@progbits,_ZN1A1fEv,comdat\n" }) |part| {
            if (std.mem.find(u8, text, part) == null) {
                std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "C++ as objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Kind = struct { []const u8, []const u8 };
    for ([_]Kind{
        .{ "x86_64-linux-musl", "\x7fELF" },
        .{ "aarch64-linux-gnu", "\x7fELF" },
        .{ "aarch64-macos", "\xcf\xfa\xed\xfe" },
        .{ "x86_64-windows-gnu", "\x64\x86" },
    }) |k| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const bytes = try testText(arena.allocator(), test_source, k[0], &.{ level, "-DNUMBER=3" });
        try std.testing.expect(starts(u8, bytes, k[1]));
    };
}

const test_exceptions =
    \\struct E { int n; };
    \\struct G { ~G(); };
    \\void may(int);
    \\int run(int n) { G g; try { may(n); if (n == 3) throw E{n}; } catch (const E &e) { return e.n; } catch (...) { throw; } return 0; }
    \\void never(int n) noexcept { may(n); }
    \\inline int once(int n) { try { may(n); } catch (int k) { return k; } return 0; }
    \\int twice(int n) { return once(n) + once(n + 1); }
;

const test_debug =
    \\namespace shop { template <class T, int N> struct Box { T items[N]; int used : 3; static int made; int add(T x) { items[0] = x; return ++made; } virtual ~Box() {} };
    \\template <class T, int N> int Box<T, N>::made;
    \\enum class Color : unsigned char { red, green = 7 }; Color last = Color::green; }
    \\struct Pair { double a; const char *b; Pair *next; };
    \\static int sum(const Pair &p, Pair by_value) {
    \\  int total = (int)p.a;
    \\  for (int i = 0; i < 3; i++) total += i;
    \\  return total + (int)by_value.a;
    \\}
    \\int run(int n) { shop::Box<char, 4> box; box.add('x'); Pair p = {1.5, "a", nullptr}; return sum(p, p) + n; }
;

test "C++ for debuggers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-macos", "x86_64-windows-gnu" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-g", level });
        for ([_][]const u8{ "\t.file 1 ", "\t.loc 1 6 0\n", "\t.asciz \"Box<char, 4>\"\n", "\t.asciz \"shop\"\n", "\t.asciz \"_ZN4shop3BoxIcLi4EE3addEc\"\n", "\t.asciz \"_vptr.Box\"\n", "\t.asciz \"green\"\n", "\t.asciz \"by_value\"\n", "\t.asciz \"total\"\n", "\t.asciz \"used\"\n" }) |part| if (std.mem.find(u8, text, part) == null) {
            std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        };
        // Only lines and functions.
        const less = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-g1", level });
        try std.testing.expect(std.mem.find(u8, less, "\t.loc 1 6 0\n") != null);
        try std.testing.expect(std.mem.find(u8, less, "\"by_value\"") == null);
        const nothing = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-g0", level });
        try std.testing.expect(std.mem.find(u8, nothing, "\t.loc") == null and std.mem.find(u8, nothing, "debug_") == null);
    };
}

test "C++ for debuggers as objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-linux-gnu", "aarch64-macos", "x86_64-macos", "x86_64-windows-gnu", "aarch64-windows-gnu" }) |triple| {
        for ([_][]const u8{ test_debug, test_exceptions }) |source| for ([_][]const u8{ "-O0", "-O2" }) |level| {
            const object = try testText(arena.allocator(), source, triple, &.{ "-g", level });
            // It is left out when the assembler does not take it.
            try std.testing.expect(std.mem.find(u8, object, "debug_info") != null or std.mem.find(u8, object, "debug_abbrev") != null);
        };
    }
}

test "exceptions as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Want = struct { []const u8, []const []const u8 };
    for ([_]Want{
        .{ "x86_64-linux-gnu", &.{ "\t.cfi_personality 155, .LW", "\t.cfi_lsda 27, .Lexception", "\t.section .gcc_except_table,\"a\",@progbits\n", "\t.section .gcc_except_table._Z4oncei,\"aG\",@progbits,_Z4oncei,comdat\n", "\t.long .LW" } },
        .{ "aarch64-macos", &.{ "\t.cfi_personality 155, ___gxx_personality_v0\n", "\t.cfi_lsda 16, Lexception", "\t.section __TEXT,__gcc_except_tab\n", "\t.long __ZTI1E@GOT-Lexception" } },
        .{ "x86_64-windows-gnu", &.{ "\t.seh_handler __gxx_personality_seh0, @unwind, @except\n", "\t.seh_handlerdata\n", "\t.quad _ZTI1E\n" } },
    }) |x| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), test_exceptions, x[0], &.{ "-S", level });
        for (x[1]) |part| if (std.mem.find(u8, text, part) == null) {
            std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        };
    };
}

test "exceptions as objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-linux-gnu", "aarch64-macos", "x86_64-macos", "x86_64-windows-gnu", "aarch64-windows-gnu" }) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| _ = try testText(arena.allocator(), test_exceptions, triple, &.{level});
    }
}
