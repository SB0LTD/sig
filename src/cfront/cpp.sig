//! C++: zpm's front end (module `sig_cxx`) reads the file and makes functions of the
//! optimizer, the printers of C write them, zpm's assembler makes the object. cfront.sig has read
//! the options that C has too; this file reads those about headers, macros and the language.
//!
//! The front end has no allocator. It gets one block of memory with fixed parts for everything;
//! when one of them is full the file is read again with twice as much.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cxx = @import("sig_cxx");
const opt = @import("sig_opt");
const cfront = @import("cfront.sig");
const Module = @import("Module.sig");
const Function = @import("Function.sig");
const x86_64 = @import("x86_64_text.sig");
const aarch64 = @import("aarch64_text.sig");
const x86 = @import("x86_text.sig");
const risc = @import("risc_text.sig");
const arm = @import("arm_text.sig");
const more_text = @import("more_text.sig");
const z_text = @import("z_text.sig");
const m68k_text = @import("m68k_text.sig");
const wasm_text = @import("wasm_text.sig");
const avr_text = @import("avr_text.sig");
const bpf_text = @import("bpf_text.sig");
const cpp_target = @import("cpp_target.sig");
const cpp_modules = @import("cpp_modules.sig");
const machine = @import("machine.sig");
const general_only = @import("../codegen/general_only.sig");
const sanitize = @import("sanitize.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;
const Job = cfront.Job;
const Error = cfront.Error;

/// Somebody who reads the program. It may be called again, when there was too little room; the
/// program is in memory only as long as it runs.
pub const Reader = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, p: *cxx.parser.Parser, pp: *const cxx.pp.Preprocessor) error{ OutOfMemory, NoSpace }!void,
};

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

// The command line.

const Setup = struct {
    quote: std.ArrayList(cxx.pp.Dir) = .empty,
    dirs: std.ArrayList(cxx.pp.Dir) = .empty,
    /// Text in front of the source, behind the macros of the target.
    text: std.ArrayList(u8) = .empty,
    o: cxx.features.Options = .{},
    pic: bool = false,
    pie: bool = false,
    hidden: bool = false,
    /// Something for debuggers.
    debug: bool = false,
    /// `text` from here on is the program's: with -undef only that is defined.
    own_text: usize = 0,
    undef: bool = false,
    /// -dM: only the macros; -dD and -dN: they stand among the rest, with what they are or without.
    dump: enum { no, macros, definitions, names } = .no,
    /// Without -P a line says where what follows comes from.
    marks: bool = true,
    comments: bool = false,
    macro_comments: bool = false,
    common: bool = false,
    prefixes: std.ArrayList([2][]const u8) = .empty,
    embed: std.ArrayList(cxx.pp.Dir) = .empty,
    trigraphs: bool = false,
    /// The assembler did not take the text.
    failed: bool = false,
};

fn setup(job: *Job, x: *const cfront.Flags) Error!Setup {
    const arena = job.arena;
    var s: Setup = .{ .debug = x.o.debug_lines };
    switch (job.language) {
        .objc => s.o = .{ .c = true, .objc = true, .standard = 17, .rtti = false },
        .objcpp => s.o.objc = true,
        .c, .assembly_with_cpp => s.o = .{ .c = true, .standard = 17, .exceptions = false, .rtti = false },
        else => {},
    }
    // Apple's system library has what blocks need.
    s.o.blocks = job.target.os.tag.isDarwin() and s.o.objc;
    s.o.msvc = (job.target.os.tag == .windows and job.target.abi == .msvc) or job.target.os.tag == .uefi;
    // One has to ask for them, and is told that there are none.
    if (cpp_target.neverUnwinds(job.target)) s.o.exceptions = false;
    var own_headers = true;
    var frameworks: std.ArrayList(cxx.pp.Dir) = .empty;
    var system: std.ArrayList(cxx.pp.Dir) = .empty;
    var after: std.ArrayList(cxx.pp.Dir) = .empty;
    try s.text.appendSlice(arena, x.text.items);
    if (x.freestanding) try s.text.appendSlice(arena, "#undef __STDC_HOSTED__\n#define __STDC_HOSTED__ 0\n");
    if (x.o.optimize) try s.text.appendSlice(arena, "#define __OPTIMIZE__ 1\n");
    if (x.o.small) try s.text.appendSlice(arena, "#define __OPTIMIZE_SIZE__ 1\n");
    if (x.o.tsan) try s.text.appendSlice(arena, "#define __SANITIZE_THREAD__ 1\n");
    s.o.thread_sanitizer = x.o.tsan;
    s.o.nonnull = x.o.ubsan.on.has(.nonnull_attribute) or x.o.ubsan.on.has(.returns_nonnull_attribute);
    if (x.o.protector.macro()) |k| try s.text.print(arena, "#define {s} {s}\n", .{ k[0], k[1] });
    var room: [2][2][]const u8 = undefined;
    for (x.o.branches.macros(x.cpu.arch, &room)) |k| try s.text.print(arena, "#define {s} {s}\n", .{ k[0], k[1] });
    try processor(job, x, &s);
    if (job.language == .assembly_with_cpp) try s.text.appendSlice(arena, "#define __ASSEMBLER__ 1\n");
    s.o.gnu_inline = s.o.c and x.o.gnu_inline;
    s.own_text = s.text.items.len;
    // Files are read behind all macros of the command line, those for their macros first.
    var macros: std.ArrayList(u8) = .empty;
    var included: std.ArrayList(u8) = .empty;
    var trigraphs: ?bool = null;
    var strict = false;
    const args = job.args;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        // Their words are not options of ours.
        if (eql(u8, arg, "-Xclang") or eql(u8, arg, "-Xclangas") or eql(u8, arg, "-target") or eql(u8, arg, "-x") or eql(u8, arg, "-o") or cfront.any(arg, &cfront.two_words)) {
            i += 1;
            continue;
        }
        if (value(args, &i, "-isystem")) |dir| {
            try system.append(arena, .{ .path = dir, .system = true });
        } else if (cut(u8, arg, "--embed-dir=") orelse value(args, &i, "--embed-dir")) |dir| {
            try s.embed.append(arena, .{ .path = dir });
        } else if (cfront.any(arg, &.{ "-trigraphs", "--trigraphs", "-ftrigraphs", "-fno-trigraphs" })) {
            trigraphs = !eql(u8, arg, "-fno-trigraphs");
        } else if (value(args, &i, "-iquote")) |dir| {
            try s.quote.append(arena, .{ .path = dir });
        } else if (value(args, &i, "-idirafter")) |dir| {
            try after.append(arena, .{ .path = dir, .system = true });
        } else if (value(args, &i, "-include")) |file| {
            try included.print(arena, "#include \"{s}\"\n", .{file});
        } else if (value(args, &i, "-imacros")) |file| {
            try macros.print(arena, "#__imacros \"{s}\"\n", .{file});
        } else if (eql(u8, arg, "-undef")) {
            s.undef = true;
        } else if (eql(u8, arg, "-P")) {
            s.marks = false;
        } else if (eql(u8, arg, "-C")) {
            if (job.language == .assembly_with_cpp) return job.fail("'-C' is not supported for assembly", .{});
            s.comments = x.emit == .preprocessed;
        } else if (eql(u8, arg, "-CC")) {
            if (job.language == .assembly_with_cpp) return job.fail("'-CC' is not supported for assembly", .{});
            s.comments = x.emit == .preprocessed;
            s.macro_comments = s.comments;
        } else if (cut(u8, arg, "-msve-vector-bits=")) |bits| {
            if (job.target.cpu.arch != .aarch64) continue;
            // `scalable`, and `512+` for at least so many: nothing that is known.
            const n = std.fmt.parseInt(u16, if (eql(u8, bits, "scalable") or std.mem.endsWith(u8, bits, "+")) "0" else bits, 10) catch 1;
            if (n % 128 != 0 or n > 2048) return job.fail("'{s}' is no size of the vectors of SVE", .{arg});
            s.o.sve_bits = n;
            try s.text.appendSlice(arena, "#undef __ARM_FEATURE_SVE_BITS\n");
            if (n != 0) try s.text.print(arena, "#define __ARM_FEATURE_SVE_BITS {d}\n", .{n});
        } else if (eql(u8, arg, "-pthread")) {
            if (job.target.os.tag != .windows) try s.text.appendSlice(arena, "#define _REENTRANT 1\n");
        } else if (cfront.anyStart(arg, &.{ "-iprefix", "-iwithprefix" })) {
            return job.fail("'{s}' is not supported for C++", .{arg});
        } else if (value(args, &i, "-iframeworkwithsysroot")) |dir| {
            return job.fail("'-iframeworkwithsysroot {s}' is not supported", .{dir});
        } else if (value(args, &i, "-iframework")) |dir| {
            try frameworks.append(arena, .{ .path = dir, .system = true, .framework = true });
        } else if (value(args, &i, "-isysroot")) |_| {
            // The directories of the headers come one by one.
        } else if (value(args, &i, "-F")) |dir| {
            try s.dirs.append(arena, .{ .path = dir, .framework = true });
        } else if (value(args, &i, "-I")) |dir| {
            try s.dirs.append(arena, .{ .path = dir });
        } else if (value(args, &i, "-D")) |macro| {
            const end = std.mem.findScalar(u8, macro, '=') orelse macro.len;
            try s.text.print(arena, "#define {s} {s}\n", .{ macro[0..end], if (end == macro.len) "1" else macro[end + 1 ..] });
        } else if (value(args, &i, "-U")) |macro| {
            try s.text.print(arena, "#undef {s}\n", .{macro});
        } else if (cut(u8, arg, "-std=")) |name| {
            strict = !starts(u8, name, "gnu");
            if (s.o.c) {
                const x_ = standardOfC(name) orelse return job.fail("'{s}' is no standard of C", .{arg});
                s.o.standard = x_[0];
                s.o.old = x_[1];
            } else s.o.standard = standard(name) orelse return job.fail("'{s}' is not supported: C++17 is the oldest", .{arg});
        } else if (eql(u8, arg, "-ansi") and s.o.c) {
            strict = true;
            s.o.standard = 11;
            s.o.old = .c90;
        } else if (eql(u8, arg, "-w") or starts(u8, arg, "-W")) {
            // A name that is not known is one of Clang's other warnings.
            _ = s.o.warnings.flag(arg);
        } else if (eql(u8, arg, "-nostdinc")) {
            own_headers = false;
        } else if (cut(u8, arg, "-fno-")) |name| {
            if (eql(u8, name, "digraphs")) return job.fail("'{s}' is not supported", .{arg});
            if (eql(u8, name, "char8_t") and s.o.c and s.o.standard >= 23) return job.fail("'{s}' is not supported for C23", .{arg});
            try switch_(&s, name, false);
        } else if (cut(u8, arg, "-f")) |name| {
            if (cut(u8, name, "macro-prefix-map=") orelse cut(u8, name, "file-prefix-map=")) |v| {
                const end = std.mem.findScalar(u8, v, '=') orelse return job.fail("'{s}' needs '=' between the old path and the new one", .{arg});
                try s.prefixes.append(arena, .{ v[0..end], v[end + 1 ..] });
            } else if (cut(u8, name, "gnuc-version=")) |v| {
                try gnuVersion(job, &s, arg, v);
            } else if (cut(u8, name, "fp-eval-method=")) |v| {
                if (!eql(u8, v, "source")) return job.fail("'{s}' is not supported: every type is calculated as it is", .{arg});
            } else if (eql(u8, name, "char8_t") and s.o.c and s.o.standard < 23) {
                return job.fail("'-fchar8_t' is not supported for C before C23", .{});
            } else if (cut(u8, name, "visibility=")) |v| {
                s.hidden = !eql(u8, v, "default");
            } else if (cut(u8, name, "ms-compatibility-version=") orelse cut(u8, name, "msc-version=")) |v| {
                s.o.msc_version = visualVersion(v) orelse return job.fail("'{s}' is no version of Visual C++", .{arg});
            } else if (s.o.objc and cfront.anyStart(name, &.{ "gnu-runtime", "gnustep", "objc-runtime=", "objc-gc" }) and !starts(u8, name, "objc-runtime=macosx")) {
                return job.fail("'{s}' is not supported: Objective-C has only Apple's runtime here", .{arg});
            } else try switch_(&s, name, true);
        } else if (starts(u8, arg, "-d") and x.emit == .preprocessed) {
            // Every letter is one; the others change nothing of the text.
            for (arg[2..]) |letter| switch (letter) {
                'M' => s.dump = .macros,
                'D' => if (s.dump != .macros) {
                    s.dump = .definitions;
                },
                'N' => if (s.dump == .no) {
                    s.dump = .names;
                },
                else => {},
            };
        }
    }
    if (job.language == .assembly_with_cpp and (s.dump == .definitions or s.dump == .names)) return job.fail("-dD and -dN are not supported for assembly", .{});
    // The standard has them up to C17, and GNU C never.
    s.trigraphs = trigraphs orelse (strict and s.o.c and s.o.standard < 23 and job.language != .assembly_with_cpp);
    try s.dirs.appendSlice(arena, system.items);
    try s.dirs.appendSlice(arena, frameworks.items);
    try s.dirs.appendSlice(arena, after.items);
    // One program at one address, or where its loader wants it.
    if (x.cpu.arch.isWasm() or x.cpu.arch == .avr or x.cpu.arch.isBpf()) {
        s.pic = false;
        s.pie = false;
    }
    if (own_headers) try s.dirs.append(arena, .{ .path = try std.fs.path.join(arena, &.{ job.lib_dir, "include" }), .system = true });
    try onlyOnce(arena, &s.dirs);
    if (x.cpu.arch.isMips() and (s.pic or s.pie or x.cpu.arch.isMips64())) try s.text.appendSlice(arena, "#define __mips_abicalls 1\n");
    if (!s.pic and !s.pie) try s.text.appendSlice(arena, "#undef __pic__\n#undef __PIC__\n");
    if (s.pie and !s.undef) try s.text.appendSlice(arena, "#define __pie__ 2\n#define __PIE__ 2\n");
    try s.text.appendSlice(arena, macros.items);
    try s.text.appendSlice(arena, included.items);
    // Nothing there would look at the tables that `-fexceptions` gives a program in C.
    if (s.o.c and cpp_target.neverUnwinds(job.target)) s.o.exceptions = false;
    if (s.o.msvc and s.o.exceptions and job.target.os.tag != .uefi and x.emit != .preprocessed) {
        // In front of the program's macros; the result of the preprocessor gets it when it is compiled.
        const path = try std.fs.path.join(arena, &.{ job.lib_dir, "include", "__msvc_exceptions.h" });
        const line = try std.fmt.allocPrint(arena, "#include \"{s}\"\n", .{path});
        try s.text.insertSlice(arena, 0, line);
        s.own_text += line.len;
    }
    return s;
}
/// A directory that is named twice counts where it is first, and as one of the system where it is one:
/// `#include_next` in its headers would find them again. As GCC and Clang do.
fn onlyOnce(arena: Allocator, dirs: *std.ArrayList(cxx.pp.Dir)) Error!void {
    const names = try arena.alloc([]const u8, dirs.items.len);
    for (names, dirs.items) |*name, dir| name.* = try std.fs.path.resolve(arena, &.{dir.path});
    var n: usize = 0;
    for (dirs.items, names, 0..) |dir, name, i| {
        const again = for (dirs.items, names, 0..) |other, its, j| {
            if (i == j or other.framework != dir.framework or !eql(u8, its, name)) continue;
            if (if (other.system == dir.system) j < i else other.system) break true;
        } else false;
        if (again) continue;
        dirs.items[n] = dir;
        n += 1;
    }
    dirs.items.len = n;
}
test onlyOnce {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var dirs: std.ArrayList(cxx.pp.Dir) = .empty;
    for ([_]cxx.pp.Dir{ .{ .path = "a" }, .{ .path = "b/" }, .{ .path = "./a" }, .{ .path = "b", .system = true }, .{ .path = "c", .system = true }, .{ .path = "x/../b", .system = true } }) |dir| try dirs.append(arena.allocator(), dir);
    try onlyOnce(arena.allocator(), &dirs);
    try std.testing.expectEqual(3, dirs.items.len);
    for (dirs.items, [_][]const u8{ "a", "b", "c" }) |dir, path| try std.testing.expectEqualStrings(path, dir.path);
}
/// `-fgnuc-version=4.2.1`: the GCC that this one says to be; 0: none.
fn gnuVersion(job: *Job, s: *Setup, arg: []const u8, text: []const u8) Error!void {
    var parts: [3]u32 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, text, '.');
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) {
        if (n == 3) return job.fail("'{s}' is no version", .{arg});
        parts[n] = std.fmt.parseInt(u32, x, 10) catch return job.fail("'{s}' is no version", .{arg});
    }
    const names = [_][]const u8{ "__GNUC__", "__GNUC_MINOR__", "__GNUC_PATCHLEVEL__" };
    for (names, parts) |name, x| {
        try s.text.print(job.arena, "#undef {s}\n", .{name});
        if (parts[0] != 0) try s.text.print(job.arena, "#define {s} {d}\n", .{ name, x });
    }
    if (parts[0] == 0) try s.text.appendSlice(job.arena, "#undef __GNUG__\n#undef __GXX_WEAK__\n");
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
    } else if (eql(u8, name, "objc-arc")) {
        // C has nothing to count.
        s.o.arc = on and s.o.objc;
    } else if (eql(u8, name, "objc-weak")) {
        s.o.weak = on and s.o.objc;
    } else if (eql(u8, name, "objc-exceptions")) {
        if (s.o.objc) s.o.exceptions = on;
    } else if (eql(u8, name, "blocks")) {
        s.o.blocks = on;
    } else if (eql(u8, name, "dollars-in-identifiers")) {
        s.o.dollars = on;
    } else if (eql(u8, name, "ms-extensions")) {
        s.o.ms_extensions = on;
    } else if (eql(u8, name, "access-control")) {
        s.o.access_control = on;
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
    } else if (eql(u8, name, "short-enums")) {
        s.o.short_enums = on;
    } else if (eql(u8, name, "common")) {
        s.common = on;
    }
}
/// 19.44.35207, 19.44 or 1944 as 1944.
fn visualVersion(text: []const u8) ?u32 {
    var parts = std.mem.splitScalar(u8, text, '.');
    const major = std.fmt.parseInt(u32, parts.first(), 10) catch return null;
    const minor = std.fmt.parseInt(u32, parts.next() orelse return if (major >= 1900 and major < 10_000) major else null, 10) catch return null;
    return if (major >= 19 and major < 100 and minor < 100) major * 100 + minor else null;
}
fn standard(name: []const u8) ?u8 {
    const year = cut(u8, name, "c++") orelse cut(u8, name, "gnu++") orelse return null;
    const Year = struct { []const u8, u8 };
    for ([_]Year{ .{ "17", 17 }, .{ "1z", 17 }, .{ "20", 20 }, .{ "2a", 20 }, .{ "23", 23 }, .{ "2b", 23 }, .{ "26", 26 }, .{ "2c", 26 } }) |y| if (eql(u8, year, y[0])) return y[1];
    return null;
}
/// C90 and C99 are read as C11 with what they have besides it.
const Standard = struct { u8, @FieldType(cxx.features.Options, "old") };
fn standardOfC(name: []const u8) ?Standard {
    const year = cut(u8, name, "gnu") orelse cut(u8, name, "iso9899:") orelse cut(u8, name, "c") orelse return null;
    const Year = struct { []const u8, Standard };
    for ([_]Year{
        .{ "89", .{ 11, .c90 } },  .{ "90", .{ 11, .c90 } },  .{ "1990", .{ 11, .c90 } }, .{ "199409", .{ 11, .c90 } }, .{ "99", .{ 11, .c99 } },   .{ "9x", .{ 11, .c99 } },
        .{ "1999", .{ 11, .c99 } }, .{ "11", .{ 11, .no } },   .{ "1x", .{ 11, .no } },    .{ "2011", .{ 11, .no } },    .{ "17", .{ 17, .no } },    .{ "18", .{ 17, .no } },
        .{ "2017", .{ 17, .no } },  .{ "2018", .{ 17, .no } }, .{ "23", .{ 23, .no } },    .{ "2x", .{ 23, .no } },      .{ "2024", .{ 23, .no } },
    }) |y| if (eql(u8, year, y[0])) return y[1];
    return null;
}
/// The macros that say what the processor and the system have besides the basics.
fn processor(job: *Job, x: *const cfront.Flags, s: *Setup) Error!void {
    const arena = job.arena;
    const cpu = &x.cpu;
    const define = "#define {s} 1\n";
    if (cpu.arch.isArm()) {
        try armMacros(job, x, s);
    } else if (cpu.arch.isRiscv()) {
        const F = std.Target.riscv.Feature;
        const Extension = struct { F, []const u8, u32 };
        try s.text.appendSlice(arena, "#define __riscv_i 2001000\n");
        for ([_]Extension{
            .{ .m, "m", 2000000 },   .{ .a, "a", 2001000 },   .{ .f, "f", 2002000 },   .{ .d, "d", 2002000 },
            .{ .m, "zmmul", 1000000 }, .{ .a, "zaamo", 1000000 }, .{ .a, "zalrsc", 1000000 }, .{ .c, "zca", 1000000 },
            .{ .zicsr, "zicsr", 2000000 }, .{ .zifencei, "zifencei", 2000000 },
            .{ .c, "c", 2000000 },   .{ .zba, "zba", 1000000 }, .{ .zbb, "zbb", 1000000 }, .{ .zbs, "zbs", 1000000 },
        }) |p| if (cpu.has(.riscv, p[0])) try s.text.print(arena, "#define __riscv_{s} {d}\n", .{ p[1], p[2] });
        const Pair = struct { F, []const u8 };
        for ([_]Pair{
            .{ .m, "__riscv_mul" },          .{ .m, "__riscv_div" },    .{ .m, "__riscv_muldiv" }, .{ .a, "__riscv_atomic" },
            .{ .c, "__riscv_compressed" },   .{ .f, "__riscv_fdiv" },   .{ .f, "__riscv_fsqrt" },
            .{ .a, "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_1" },
            .{ .a, "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_2" },
            .{ .a, "__GCC_HAVE_SYNC_COMPARE_AND_SWAP_4" },
        }) |p| if (cpu.has(.riscv, p[0])) try s.text.print(arena, define, .{p[1]});
        if (cpu.hasAll(.riscv, &.{ .c, .d })) try s.text.appendSlice(arena, "#define __riscv_zcd 1000000\n");
        try s.text.print(arena, define, .{if (cpu.has(.riscv, .unaligned_access)) "__riscv_misaligned_fast" else "__riscv_misaligned_avoid"});
        if (cpu.arch.isRiscv64() and cpu.has(.riscv, .a)) try s.text.print(arena, define, .{"__GCC_HAVE_SYNC_COMPARE_AND_SWAP_8"});
        // What it has, and how floats are passed, which may be another way.
        if (cpu.has(.riscv, .f)) try s.text.print(arena, "#define __riscv_flen {d}\n", .{@as(u32, if (cpu.has(.riscv, .d)) 64 else 32)});
        try s.text.print(arena, "#define __riscv_float_abi_{s} 1\n", .{switch (general_only.passed(job.target)) {
            0 => "soft",
            4 => "single",
            else => "double",
        }});
    } else if (cpu.arch.isMips()) {
        const wide = cpu.arch.isMips64();
        const facts = cfront.mips(cpu);
        const six = std.mem.eql(u8, cpu.model.name, "mips32r6");
        try s.text.print(arena, "#define __mips_isa_rev {d}\n#define __mips_{s}_float 1\n#define __mips_fpr {d}\n#define _MIPS_FPSET {d}\n#define _MIPS_SPFPSET {d}\n", .{
            facts.release,
            @as([]const u8, if (general_only.needed(job.target)) "soft" else "hard"),
            // The registers of o32 are used so that both of their sizes do.
            @as(u32, if (wide or six) 64 else if (std.mem.eql(u8, cpu.model.name, "mips1")) 32 else 0),
            @as(u32, if (wide or six) 32 else 16),
            @as(u32, if (wide or six) 32 else 16),
        });
        if (facts.nan2008) try s.text.print(arena, define, .{"__mips_nan2008"});
        if (cpu.has(.mips, .abs2008)) try s.text.print(arena, define, .{"__mips_abs2008"});
        for ([_][]const u8{ "1", "2", "4", "8" }) |n| if (wide or n[0] != '8') try s.text.print(arena, "#define __GCC_HAVE_SYNC_COMPARE_AND_SWAP_{s} 1\n", .{n});
    } else if (cpu.arch.isPowerpc()) {
        const F = std.Target.powerpc.Feature;
        const Pair = struct { F, []const u8 };
        try s.text.appendSlice(arena, "#define __powerpc 1\n#define __PPC 1\n");
        if (general_only.needed(job.target)) try s.text.appendSlice(arena, "#define _SOFT_FLOAT 1\n#define _SOFT_DOUBLE 1\n");
        if (cpu.arch != .powerpc) try s.text.print(arena, define, .{"_CALL_LINUX"});
        for ([_]Pair{
            .{ .fsqrt, "_ARCH_PPCSQ" },        .{ .fres, "_ARCH_PPCGR" },
            .{ .fcpsgn, "_ARCH_PWR5X" },       .{ .fprnd, "_ARCH_PWR5" },
            .{ .cmpb, "_ARCH_PWR6" },          .{ .popcntd, "_ARCH_PWR7" },
            .{ .direct_move, "_ARCH_PWR8" },   .{ .isa_v30_instructions, "_ARCH_PWR9" },
            .{ .isa_v31_instructions, "_ARCH_PWR10" },
        }) |p| if (cpu.has(.powerpc, p[0])) try s.text.print(arena, define, .{p[1]});
        for ([_][]const u8{ "1", "2", "4", "8" }) |n| if (cpu.arch != .powerpc or n[0] != '8') try s.text.print(arena, "#define __GCC_HAVE_SYNC_COMPARE_AND_SWAP_{s} 1\n", .{n});
    } else if (cpu.arch == .s390x) {
        const version: u32 = if (cpu.has(.s390x, .minste3)) 13 else if (cpu.has(.s390x, .vx)) 11 else if (cpu.has(.s390x, .te)) 10 else if (cpu.has(.s390x, .distops)) 9 else 8;
        try s.text.print(arena, "#define __ARCH__ {d}\n#define __LONG_DOUBLE_128__ 1\n", .{version});
        if (cpu.has(.s390x, .te)) try s.text.print(arena, define, .{"__HTM__"});
        if (cpu.has(.s390x, .vx) and !general_only.needed(job.target)) try s.text.print(arena, define, .{"__VX__"});
        for ([_][]const u8{ "1", "2", "4", "8" }) |n| try s.text.print(arena, "#define __GCC_HAVE_SYNC_COMPARE_AND_SWAP_{s} 1\n", .{n});
    } else if (cpu.arch.isSparc()) {
        const wide = cpu.arch == .sparc64;
        try s.text.print(arena, define, .{"__LONG_DOUBLE_128__"});
        if (general_only.needed(job.target)) try s.text.print(arena, define, .{"_SOFT_FLOAT"});
        if (!wide) try s.text.print(arena, define, .{if (cpu.has(.sparc, .v9)) "__sparc_v9__" else "__sparc_v8__"});
        if (!hasLocks(cpu)) for ([_][]const u8{ "1", "2", "4", "8" }) |n| if (wide or n[0] != '8') try s.text.print(arena, "#define __GCC_HAVE_SYNC_COMPARE_AND_SWAP_{s} 1\n", .{n});
    } else if (cpu.arch == .m68k) {
        const F = std.Target.m68k.Feature;
        const Pair = struct { F, []const u8 };
        if (general_only.needed(job.target)) try s.text.appendSlice(arena, "#undef __HAVE_68881__\n");
        for ([_]Pair{ .{ .isa_68060, "mc68060" }, .{ .isa_68040, "mc68040" }, .{ .isa_68030, "mc68030" }, .{ .isa_68020, "mc68020" } }) |p| if (cpu.has(.m68k, p[0])) {
            try s.text.print(arena, "#define {s} 1\n#define __{s} 1\n#define __{s}__ 1\n", .{ p[1], p[1], p[1] });
            break;
        };
        for ([_][]const u8{ "1", "2", "4" }) |n| try s.text.print(arena, "#define __GCC_HAVE_SYNC_COMPARE_AND_SWAP_{s} 1\n", .{n});
    } else if (cpu.arch == .avr) {
        try cpp_target.avr(arena, &s.text, cpu);
    } else if (cpu.arch.isBpf()) {
        try cpp_target.bpf(arena, &s.text, job.target, cpu);
    } else if (cpu.arch.isWasm()) {
        for (cpu.arch.allFeaturesList()) |f| if (cpu.features.isEnabled(f.index)) try s.text.print(arena, "#define __wasm_{s}__ 1\n", .{f.name});
        s.o.wasm_exceptions = x.wasm_exceptions;
        if (x.wasm_exceptions) try s.text.print(arena, define, .{"__WASM_EXCEPTIONS__"});
        switch (job.target.os.tag) {
            .freestanding, .other => {},
            .wasi => try s.text.appendSlice(arena, "#define __wasi__ 1\n#define _GNU_SOURCE 1\n"),
            .emscripten => try s.text.appendSlice(arena, "#define __EMSCRIPTEN__ 1\n#define __unix 1\n#define __unix__ 1\n#define unix 1\n#define _GNU_SOURCE 1\n"),
            else => try s.text.appendSlice(arena, "#define _GNU_SOURCE 1\n"),
        }
        // In C the program says whether it wants more than the standard has.
        if (s.o.c) try s.text.appendSlice(arena, "#undef _GNU_SOURCE\n");
        if (cpu.has(.wasm, .atomics)) try s.text.print(arena, define, .{"_REENTRANT"});
    } else if (cpu.arch == .loongarch64 or cpu.arch == .loongarch32) {
        // Of the convention, not of the processor.
        try s.text.appendSlice(arena, switch (general_only.passed(job.target)) {
            0 => "#define __loongarch_frlen 0\n#define __loongarch_soft_float 1\n",
            4 => "#define __loongarch_frlen 32\n#define __loongarch_hard_float 1\n#define __loongarch_single_float 1\n",
            else => "#define __loongarch_frlen 64\n#define __loongarch_hard_float 1\n#define __loongarch_double_float 1\n",
        });
    } else if (cpu.arch == .x86_64 or cpu.arch == .x86) {
        s.o.x86 = true;
        // The macro is the name in capitals. What every processor here has is there already.
        const names = "sse3 ssse3 sse4_1 sse4_2 sse4a avx avx2 fma f16c fma4 xop bmi bmi2 popcnt lzcnt aes vaes pclmul vpclmulqdq gfni sha sha512 sm3 sm4 " ++
            "adx rdrnd rdseed rdpid rdpru fsgsbase xsave xsaveopt xsavec xsaves rtm prfchw tbm lwp mwaitx movbe pku clflushopt clwb wbnoinvd clzero " ++
            "avx512f avx512cd avx512bw avx512dq avx512vl avx512vpopcntdq avx512vnni avx512bf16 avx512fp16 avx512bitalg avx512vbmi avx512vbmi2 avx512ifma avx512vp2intersect " ++
            "avxvnni avxvnniint8 avxvnniint16 avxifma avxneconvert cmpccxadd raoint shstk sgx prefetchi kl widekl cldemote waitpkg movdiri movdir64b pconfig ptwrite " ++
            "invpcid enqcmd hreset serialize tsxldtrk uintr usermsr crc32 amx_tile amx_int8 amx_bf16 amx_fp16 amx_complex";
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        while (it.next()) |name| {
            const f = std.meta.stringToEnum(std.Target.x86.Feature, name) orelse continue;
            if (!cpu.has(.x86, f)) continue;
            var buf: [32]u8 = undefined;
            std.ascii.upperString(buf[0..name.len], name);
            try s.text.print(arena, "#define __{s}__ 1\n", .{buf[0..name.len]});
        }
        for ([_][]const u8{ "10_1", "10_2" }) |v| {
            const f: std.Target.x86.Feature = if (v[3] == '1') .avx10_1 else .avx10_2;
            if (cpu.has(.x86, f)) try s.text.print(arena, "#define __AVX{s}__ 1\n#define __AVX{s}_512__ 1\n", .{ v, v });
        }
        if (cpu.has(.x86, .avx512vl)) try s.text.print(arena, define, .{"__EVEX256__"});
        if (cpu.arch == .x86_64 and cpu.has(.x86, .cx16)) try s.text.print(arena, define, .{"__GCC_HAVE_SYNC_COMPARE_AND_SWAP_16"});
    } else {
        const F = std.Target.aarch64.Feature;
        const vectors = cpu.arch == .aarch64;
        // Nothing about SME, whose functions there are not, and nothing about operators on vectors of SVE.
        if (vectors and !x.o.general_only and cpu.has(.aarch64, .sve)) for ([_]struct { F, []const u8 }{
            .{ .sve, "SVE" },           .{ .sve2, "SVE2" },             .{ .sve2p1, "SVE2p1" },     .{ .sve_aes, "SVE2_AES" },
            .{ .sve_sha3, "SVE2_SHA3" }, .{ .sve_sm4, "SVE2_SM4" },      .{ .sve_bitperm, "SVE2_BITPERM" }, .{ .bf16, "SVE_BF16" },
            .{ .i8mm, "SVE_MATMUL_INT8" }, .{ .f32mm, "SVE_MATMUL_FP32" }, .{ .f64mm, "SVE_MATMUL_FP64" },
        }) |f| if (cpu.has(.aarch64, f[0])) try s.text.print(arena, "#define __ARM_FEATURE_{s} 1\n", .{f[1]});
        for ([_]struct { F, []const u8 }{
            .{ .lse, "ATOMICS" },        .{ .crc, "CRC32" },    .{ .aes, "AES" },         .{ .sha2, "SHA2" },
            .{ .dotprod, "DOTPROD" },    .{ .rdm, "QRDMX" },    .{ .i8mm, "MATMUL_INT8" }, .{ .fullfp16, "FP16_SCALAR_ARITHMETIC" },
            .{ .fullfp16, "FP16_VECTOR_ARITHMETIC" }, .{ .fp16fml, "FP16_FML" }, .{ .sha3, "SHA3" }, .{ .sha3, "SHA512" },
            .{ .sm4, "SM3" },            .{ .sm4, "SM4" },      .{ .complxnum, "COMPLEX" }, .{ .jsconv, "JCVT" },
            .{ .fptoint, "FRINT" },
        }) |f| if (cpu.has(.aarch64, f[0]) and (vectors or f[0] == .lse or f[0] == .crc or f[0] == .jsconv)) try s.text.print(arena, "#define __ARM_FEATURE_{s} 1\n", .{f[1]});
        if (vectors and cpu.hasAll(.aarch64, &.{ .aes, .sha2 })) try s.text.print(arena, define, .{"__ARM_FEATURE_CRYPTO"});
        if (vectors and !x.o.general_only) try s.text.appendSlice(arena, "#define __ARM_NEON_FP 0xE\n");
        try s.text.appendSlice(arena, "#define __ARM_FEATURE_NUMERIC_MAXMIN 1\n#define __ARM_FEATURE_DIRECTED_ROUNDING 1\n");
    }
    try cpp_target.system(arena, &s.text, job.target);
}
/// The macros of ARM's C language extensions (ACLE) that depend on the processor.
fn armMacros(job: *Job, x: *const cfront.Flags, s: *Setup) Error!void {
    const arena = job.arena;
    const cpu = &x.cpu;
    const facts = cfront.arm(cpu);
    const m_profile = cpu.has(.arm, .mclass);
    const Version = struct { u8, []const u8 };
    const v: Version = if (cpu.has(.arm, .v8) and !m_profile)
        .{ 8, if (cpu.has(.arm, .rclass)) "8R" else "8A" }
    else if (cpu.has(.arm, .v8m_main))
        .{ 8, "8M_MAIN" }
    else if (facts.v7)
        .{ 7, if (!m_profile) (if (cpu.has(.arm, .rclass)) "7R" else "7A") else if (cpu.has(.arm, .dsp)) "7EM" else "7M" }
    else if (cpu.has(.arm, .v6t2))
        .{ 6, "6T2" }
    else if (cpu.has(.arm, .v6m))
        .{ 6, "6M" }
    else if (facts.v6k)
        .{ 6, "6K" }
    else
        .{ 6, "6" };
    const thumb2 = v[0] >= 7 or eql(u8, v[1], "6T2");
    try s.text.print(arena, "#define __ARM_ARCH {d}\n#define __ARM_ARCH_{s}__ 1\n#define __ARM_ARCH_ISA_THUMB {d}\n", .{ v[0], v[1], @as(u32, if (thumb2) 2 else 1) });
    if (!m_profile) try s.text.appendSlice(arena, "#define __ARM_ARCH_ISA_ARM 1\n");
    const profile: u8 = if (cpu.has(.arm, .aclass)) 'A' else if (cpu.has(.arm, .rclass)) 'R' else if (m_profile) 'M' else 0;
    if (profile != 0) try s.text.print(arena, "#define __ARM_ARCH_PROFILE '{c}'\n", .{profile});
    // Of 1, 2, 4 and 8 bytes.
    try s.text.print(arena, "#define __ARM_FEATURE_LDREX {d}\n", .{@as(u32, if (m_profile) 7 else if (facts.v6k) 15 else 4)});
    const Pair = struct { bool, []const u8 };
    for ([_]Pair{
        .{ !eql(u8, v[1], "6M"), "__ARM_FEATURE_CLZ" },
        .{ !eql(u8, v[1], "6M"), "__ARM_FEATURE_SAT" },
        .{ !m_profile or cpu.has(.arm, .dsp), "__ARM_FEATURE_DSP" },
        .{ !m_profile or cpu.has(.arm, .dsp), "__ARM_FEATURE_SIMD32" },
        .{ !m_profile or v[0] >= 7, "__ARM_FEATURE_QBIT" },
        .{ facts.hdiv, "__ARM_FEATURE_IDIV" },
        .{ facts.hdiv, "__ARM_ARCH_EXT_IDIV__" },
        .{ facts.fma, "__ARM_FEATURE_FMA" },
        .{ facts.neon, "__ARM_NEON" },
        .{ facts.neon, "__ARM_NEON__" },
        .{ facts.neon and cpu.has(.arm, .aes), "__ARM_FEATURE_AES" },
        .{ facts.neon and cpu.has(.arm, .sha2), "__ARM_FEATURE_SHA2" },
        .{ facts.neon and cpu.hasAll(.arm, &.{ .aes, .sha2 }), "__ARM_FEATURE_CRYPTO" },
        .{ facts.neon and cpu.has(.arm, .dotprod), "__ARM_FEATURE_DOTPROD" },
        .{ facts.neon and cpu.has(.arm, .i8mm), "__ARM_FEATURE_MATMUL_INT8" },
        .{ facts.neon and cpu.has(.arm, .v8_1a), "__ARM_FEATURE_QRDMX" },
        .{ cpu.has(.arm, .crc), "__ARM_FEATURE_CRC32" },
        .{ v[0] == 8 and !m_profile, "__ARM_FEATURE_NUMERIC_MAXMIN" },
        .{ v[0] == 8 and !m_profile, "__ARM_FEATURE_DIRECTED_ROUNDING" },
        .{ !x.o.strict_align, "__ARM_FEATURE_UNALIGNED" },
        .{ facts.fpu == .none, "__SOFTFP__" },
        .{ job.target.abi.float() != .soft, "__ARM_PCS_VFP" },
    }) |p| if (p[0]) try s.text.print(arena, "#define {s} 1\n", .{p[1]});
    // Bits: 2 halves, 4 `float`, 8 `double`.
    if (facts.neon) try s.text.print(arena, "#define __ARM_NEON_FP {d}\n", .{@as(u32, if (facts.fma) 6 else 4)});
    if (facts.fpu != .none) try s.text.print(arena, "#define __ARM_FP {d}\n", .{@as(u32, if (facts.fma) 2 else 0) + @as(u32, if (facts.fpu == .double) 12 else 4)});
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
        const text: ?[]const u8 = if (eql(u8, path, "-")) standard: {
            var in = Io.File.stdin().readerStreaming(f.job.io, &.{});
            break :standard in.interface.allocRemaining(f.arena, .unlimited) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        } else Io.Dir.cwd().readFileAlloc(f.job.io, path, f.arena, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        try f.known.put(f.arena, try f.arena.dupe(u8, path), text);
        return text;
    }
};

/// A processor that changes nothing at once that several threads share: the library does it.
fn hasLocks(cpu: *const std.Target.Cpu) bool {
    return cpu.arch == .sparc and !cpu.hasAny(.sparc, &.{ .v9, .hasleoncasa });
}

// One file.

/// A computer of 32 bits has no room for more.
const most_parts = if (@sizeOf(usize) == 8) 256 else 8;

fn whole(job: *Job, x: *cfront.Flags) Error!void {
    const source = x.source orelse return job.fail("no input file", .{});
    var target = cpp_target.of(job.target) orelse return job.fail("{s} is not supported for this target", .{switch (job.language) {
        .objc, .objcpp => "Objective-C",
        .c => if (job.reader != null) "translate-c" else "C",
        .assembly_with_cpp => "assembly with a preprocessor",
        else => "C++",
    }});
    if (x.long_double != 0) target.long_double = x.long_double;
    target.ieee_long_double = x.ieee_long_double;
    if (x.short_wchar) target.short_wchar = true;
    target.locks = hasLocks(&x.cpu);
    var arena: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena.deinit();
    var s = try setup(job, x);
    s.o.keep = job.reader != null;
    s.o.strict_align = x.o.strict_align;
    if (s.o.exceptions and x.emit != .preprocessed) if (cpp_target.noExceptions(job.target, x.wasm_exceptions)) |name|
        return job.fail("exceptions are not supported on {s}: compile this with -fno-exceptions", .{name});
    const text = if (s.undef) s.text.items[s.own_text..] else blk: {
        const buffer = try arena.allocator().alloc(u8, 1 << 17);
        var w: Io.Writer = .fixed(buffer);
        cxx.target.predefined(target, s.o, &w) catch return job.fail("the macros of the target do not fit", .{});
        break :blk try std.mem.concat(arena.allocator(), u8, &.{ w.buffered(), s.text.items });
    };
    var files: Files = .{ .job = job, .arena = arena.allocator() };
    var finder: cpp_modules.Finder = .{ .m = &x.modules, .arena = arena.allocator(), .reader = .{ .ctx = &files, .read = Files.read } };
    const stamp = try cpp_modules.stamp(job, x, &s.o);
    if (x.modules.only and (s.o.c or s.o.standard < 20)) return job.fail("modules need C++20: --precompile goes with -std=c++20 or later", .{});
    // Tables of numbers take room by the size of the source, which is known of what was read before.
    const main = try files.load(source);
    // Eighths of what the front end thinks is plenty. Few files have a token in every eight bytes only:
    // for the largest the first attempts are left out.
    var part: u64 = 1;
    while (part < most_parts and part * 4_000_000 < (if (main) |t| t.len else 0)) part *= 2;
    while (part <= most_parts) {
        var read: usize = 0;
        for (files.known.values()) |t| read +|= if (t) |b| b.len else 0;
        const size: usize = @as(usize, @intCast((part << 31) / 8)) +| 16 *| read;
        const mem = Reserved.take(job.gpa, size) catch |e| if (part > 16) break else return e;
        defer Reserved.free(job.gpa, mem);
        const in: Input = .{ .source = source, .target = target, .predefined = text, .files = &files, .part = part, .finder = &finder, .stamp = stamp };
        const done = if (attempt(job, x, &s, in, mem)) |_| aside(job, x, &s, in, mem) else |e| e;
        done catch |e| switch (e) {
            error.NoSpace => {
                if (@import("builtin").mode == .debug and part == most_parts) if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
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

/// Memory of which a file needs only a part, but nobody knows which. Windows counts all of it as used
/// unless it is reserved and then committed piece by piece; with a file for every processor that is more
/// than a computer has. Other systems do that by themselves; Linux has to be told that this is no mistake.
const Reserved = struct {
    const on = @import("builtin").os.tag == .windows;
    const windows = std.os.windows;

    const linux = @import("builtin").os.tag == .linux;

    fn take(gpa: Allocator, size: usize) error{OutOfMemory}![]align(16) u8 {
        if (linux) return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch error.OutOfMemory;
        if (!on) return gpa.alignedAlloc(u8, .@"16", size);
        var at: ?*anyopaque = null;
        var n: windows.SIZE_T = size;
        if (windows.ntdll.NtAllocateVirtualMemory(windows.GetCurrentProcess(), @ptrCast(&at), 0, &n, .{ .RESERVE = true }, .{ .READWRITE = true }) != .SUCCESS) return error.OutOfMemory;
        const p: [*]align(16) u8 = @ptrCast(@alignCast(at.?));
        return p[0..size];
    }
    fn free(gpa: Allocator, mem: []align(16) u8) void {
        if (linux) return std.posix.munmap(@alignCast(mem));
        if (!on) return gpa.free(mem);
        var at: ?*anyopaque = mem.ptr;
        var n: windows.SIZE_T = 0;
        _ = windows.ntdll.NtFreeVirtualMemory(windows.GetCurrentProcess(), @ptrCast(&at), &n, .{ .RELEASE = true });
    }
    const commit: ?cxx.base.Commit = if (on) commitPages else null;
    fn commitPages(mem: []u8) bool {
        if (mem.len == 0) return true;
        var at: ?*anyopaque = mem.ptr;
        var n: windows.SIZE_T = mem.len;
        return windows.ntdll.NtAllocateVirtualMemory(windows.GetCurrentProcess(), @ptrCast(&at), 0, &n, .{ .COMMIT = true }, .{ .READWRITE = true }) == .SUCCESS;
    }
};

/// `caps` with `part` eighths of every number.
fn scaled(caps: anytype, part: u64) @TypeOf(caps) {
    var r = caps;
    inline for (comptime std.meta.fieldNames(@TypeOf(caps))) |name| {
        const f = &@field(r, name);
        if (@TypeOf(f.*) == u32) f.* = @intCast(@min(@max(1000, f.* * part / 8), std.math.maxInt(u32) / 4)) else f.* = scaled(f.*, part);
    }
    return r;
}

const Input = struct { source: []const u8, target: cxx.target.Target, predefined: []const u8, files: *Files, part: u64, finder: *cpp_modules.Finder, stamp: []const u8 };

/// `alone`: nothing is read that is imported, and the result is text.
fn reading(job: *const Job, x: *const cfront.Flags, s: *const Setup, in: *const Input, alone: bool) cxx.pp.Options {
    const assembly = job.language == .assembly_with_cpp;
    return .{
        .quote_dirs = s.quote.items,
        .dirs = s.dirs.items,
        .predefined = in.predefined,
        .features = s.o,
        .assembly = assembly,
        .events = s.dump == .definitions or s.dump == .names,
        .comments = s.comments,
        .macro_comments = s.macro_comments,
        .prefixes = s.prefixes.items,
        .embed_dirs = s.embed.items,
        .trigraphs = s.trigraphs,
        .tables = !assembly and !alone and job.reader == null,
        .modules = if (s.o.c or s.o.standard < 20 or job.reader != null) null else .{
            .ctx = in.finder,
            .find = cpp_modules.Finder.find,
            .splice = !alone,
            .stamp = in.stamp,
            // The importers of a module have nothing to do with it.
            .private = x.emit == .preprocessed or !alone,
        },
    };
}

/// What is written besides the object: a module file, and what the file needs of others.
fn aside(job: *Job, x: *const cfront.Flags, s: *const Setup, in: Input, mem: []align(16) u8) (Error || error{NoSpace})!void {
    if (!cpp_modules.writes(&x.modules) or x.emit == .preprocessed) return;
    var a: cxx.base.Arena = .{ .mem = mem, .commit = Reserved.commit };
    var symbols: cxx.base.Symbols = cxx.base.Symbols.init(&a, @intCast(125_000 * in.part), @intCast(in.part << 23)) catch |e| return broken(job, e);
    var log: cxx.base.Log = cxx.base.Log.init(&a, 1000) catch |e| return broken(job, e);
    var pp: cxx.pp.Preprocessor = cxx.pp.Preprocessor.init(&a, &symbols, &log, .{ .ctx = in.files, .read = Files.read }, reading(job, x, s, &in, true), scaled(cxx.pp.Caps{}, in.part)) catch |e| return broken(job, e);
    pp.run(in.source) catch |e| if (e == error.NoSpace) return error.NoSpace;
    if (in.files.no_memory or in.finder.no_memory) return error.OutOfMemory;
    if (log.errors != 0) return report(job, &pp, &log);
    if (x.modules.deps) try cpp_modules.writeDeps(job, x, in.source, &pp);
    if (pp.modules == null or (!x.modules.only and x.modules.output == null)) return;
    var text: Io.Writer.Allocating = .init(job.gpa);
    defer text.deinit();
    preprocessed(&pp, s, &text.writer) catch return error.OutOfMemory;
    return cpp_modules.writeModule(job, x, in.source, in.stamp, &pp, in.finder, text.written());
}

fn attempt(job: *Job, x: *cfront.Flags, s: *Setup, in: Input, mem: []align(16) u8) (Error || error{NoSpace})!void {
    var a: cxx.base.Arena = .{ .mem = mem, .commit = Reserved.commit };
    var symbols: cxx.base.Symbols = cxx.base.Symbols.init(&a, @intCast(125_000 * in.part), @intCast(in.part << 23)) catch |e| return broken(job, e);
    var log: cxx.base.Log = cxx.base.Log.init(&a, 1000) catch |e| return broken(job, e);
    const assembly = job.language == .assembly_with_cpp;
    var pp: cxx.pp.Preprocessor = cxx.pp.Preprocessor.init(&a, &symbols, &log, .{ .ctx = in.files, .read = Files.read }, reading(job, x, s, &in, x.emit == .preprocessed), scaled(cxx.pp.Caps{}, in.part)) catch |e| return broken(job, e);
    pp.run(in.source) catch |e| if (e == error.NoSpace) return error.NoSpace;
    if (in.files.no_memory or in.finder.no_memory) return error.OutOfMemory;
    if (log.errors != 0) return report(job, &pp, &log);
    if (x.modules.deps and x.emit == .preprocessed) try cpp_modules.writeDeps(job, x, in.source, &pp);
    if (x.dep.on) {
        try dependencies(job, x, in.source, &pp);
        if (x.dep.alone) return;
    }
    if (assembly or x.emit == .preprocessed) {
        var text: Io.Writer.Allocating = .init(job.gpa);
        defer text.deinit();
        const w = &text.writer;
        (if (s.dump == .macros) cxx.pp_text.macros(&pp, w) else if (assembly) cxx.pp_text.assembly(&pp, w) else preprocessed(&pp, s, w)) catch return error.OutOfMemory;
        try tell(job, &pp, &log);
        if (x.emit != .object) return cfront.writeOut(job, x.output, text.written());
        return cfront.assembleTo(job, x, text.written(), null);
    }

    var caps = scaled(cxx.unit.Caps{}, in.part);
    // The bytes of tables are kept with the strings.
    var numbers: u64 = 4 * @as(u64, pp.out.len);
    for (pp.tables.slice()) |t| numbers += 8 * @as(u64, t.count);
    caps.strings += @intCast(@min(numbers, 1 << 31));
    var u: cxx.unit.Unit = cxx.unit.Unit.init(&a, &symbols, &log, in.target, s.o, pp.out.slice(), caps) catch |e| return broken(job, e);
    u.warnings = &pp.warnings;
    u.lines = &pp;
    var p: cxx.parser.Parser = cxx.parser.Parser.init(&a, &u) catch |e| return broken(job, e);
    if (pp.modules) |k| cxx.modules.begin(&a, &p, k) catch |e| return if (e == error.NoSpace) error.NoSpace else job.fail("the parts of the modules in '{s}' do not fit together", .{in.source});
    cxx.decl.translationUnit(&p) catch |e| if (e == error.NoSpace) return error.NoSpace;
    if (log.errors != 0) return report(job, &pp, &log);
    if (job.reader) |r| try r.run(r.ctx, &p, &pp) else if (!x.check and !x.header and !x.modules.only) try generate(job, x, s, in, &a, &p, &pp);
    // Only now: with too little room everything is read once more.
    return tell(job, &pp, &log);
}
fn broken(job: *Job, e: anyerror) (Error || error{NoSpace}) {
    return if (e == error.NoSpace) error.NoSpace else job.fail("the C++ compiler cannot start: {t}", .{e});
}

/// What the front end has to say; there is an error in it.
fn report(job: *Job, pp: *const cxx.pp.Preprocessor, log: *const cxx.base.Log) Error {
    try tell(job, pp, log);
    for (job.messages.items) |m| if (m.kind == .@"error") return error.Failed;
    return job.fail("compilation failed", .{});
}

/// Errors, warnings and notes for the user.
fn tell(job: *Job, pp: *const cxx.pp.Preprocessor, log: *const cxx.base.Log) error{OutOfMemory}!void {
    for (log.list.slice()) |m| {
        // Nobody can do anything about the headers of the system.
        if (m.severity == .warning and (pp.warnings.first.silent or (if (pp.fileAt(m.loc)) |f| f.system else false))) continue;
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
}

/// The tokens as text, with lines like those of the source.
fn preprocessed(pp: *const cxx.pp.Preprocessor, s: *const Setup, w: *Io.Writer) Io.Writer.Error!void {
    var event: u32 = 0;
    var path: []const u8 = "";
    var line: u32 = 0;
    var word = false;
    var glued = false;
    for (pp.out.slice(), 0..) |t, i| {
        if ((s.dump == .definitions or s.dump == .names) and try cxx.pp_text.events(pp, &event, @intCast(i), s.dump == .names, w)) {
            path = "";
            word = false;
            glued = true;
        }
        if (t.kind == .eof) break;
        if (t.kind == .pragma) {
            // A line of its own; what follows says again where it is.
            try w.print("\n#pragma {s}\n", .{pp.symbols.text(t.sym)});
            path = "";
            word = false;
            glued = true;
            continue;
        }
        const spelled = if (t.sym == cxx.base.none) t.kind.punct() else pp.symbols.text(t.sym);
        const is_word = spelled.len != 0 and (std.ascii.isAlphanumeric(spelled[0]) or spelled[0] == '_' or spelled[0] == '"' or spelled[0] == '\'' or spelled[0] >= 0x80);
        if (t.flags.bol or path.len == 0) {
            const at = pp.where(t.loc);
            if (!eql(u8, at.path, path) or at.line < line or at.line > line + 8) {
                if (!s.marks) try w.writeByte('\n') else try w.print("\n# {d} \"", .{at.line});
                if (s.marks) for (at.path) |c| {
                    if (c == '\\' or c == '"') try w.writeByte('\\');
                    try w.writeByte(c);
                };
                if (s.marks) try w.writeAll("\"\n");
            } else for (line..at.line) |_| try w.writeByte('\n');
            path = at.path;
            line = at.line;
        } else if (t.flags.space or (word == is_word and !glued)) try w.writeByte(' ');
        try w.writeAll(spelled);
        word = is_word;
        glued = t.flags.glued;
        // A comment. Behind one that ends with its line nothing may stand, and one may have several.
        if (t.kind == .other and spelled.len > 1 and spelled[0] == '/') {
            line += @intCast(std.mem.count(u8, spelled, "\n"));
            if (std.mem.indexOf(u8, spelled, "//") != null) {
                try w.writeByte('\n');
                path = "";
            }
        }
    }
    try w.writeByte('\n');
}

/// The files that were read, as a rule of make.
fn dependencies(job: *Job, x: *const cfront.Flags, source: []const u8, pp: *const cxx.pp.Preprocessor) Error!void {
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(job.gpa);
    try files.append(job.gpa, source);
    for (pp.files.slice()) |*f| {
        const path = pp.symbols.text(f.path);
        if (!eql(u8, path, "<built-in>") and (!f.system or x.dep.system or cpp_modules.isOwn(pp, f.src))) try files.append(job.gpa, path);
    }
    for (pp.embedded.slice()) |f| try files.append(job.gpa, pp.symbols.text(f));
    return @import("driver.sig").writeRule(job, x, source, files.items);
}

// The object.

fn generate(job: *Job, x: *cfront.Flags, s: *Setup, in: Input, a: *cxx.base.Arena, p: *cxx.parser.Parser, pp: *const cxx.pp.Preprocessor) (Error || error{NoSpace})!void {
    const t = job.target;
    const o = &x.o;
    o.hosted = !x.freestanding;
    if (t.cpu.arch.isBpf()) {
        // The names of sections mean something to the kernel's loaders. Solana's linker keeps whole
        // sections, and refuses a variable only where something uses it.
        o.function_sections = t.os.tag == .solana;
        o.data_sections = o.function_sections;
    }
    var arena: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena.deinit();
    // What the printers of functions write with.
    var c: Module = .{
        .gpa = job.gpa,
        .arena = arena.allocator(),
        .arch = cfront.archOf(t),
        .format = switch (t.ofmt) {
            .coff => .coff,
            .macho => .macho,
            else => .elf,
        },
        .abi = cfront.abiOf(t),
        .features = cfront.without(cfront.features(&x.cpu), x.o.general_only),
        .lse = x.cpu.arch.isAarch64() and x.cpu.has(.aarch64, .lse),
        .arm = cfront.arm(&x.cpu),
        .riscv = cfront.riscv(&x.cpu),
        .loong = cfront.loong(&x.cpu),
        .mips = cfront.mips(&x.cpu),
        .ppc = cfront.ppc(t, &x.cpu),
        .z = cfront.z(&x.cpu),
        .sparc = cfront.sparc(&x.cpu),
        .m68k = cfront.m68k(&x.cpu),
        .avr = cfront.avr(&x.cpu),
        .bpf = cfront.bpf(t, &x.cpu),
        .wasm = try cfront.wasm(arena.allocator(), &x.cpu),
        .in_order = (t.cpu.arch == .loongarch64 or t.cpu.arch == .loongarch32) and x.cpu.has(.loongarch, .ld_seq_sa),
        .o = o.*,
        .directory = try cfront.directory(job, arena.allocator(), o),
        .io = job.io,
        .out = .init(job.gpa),
    };
    defer c.deinit();
    c.o.pic = s.pic and !s.pie;
    c.o.pie = s.pie;
    try cfront.checkModel(job, &c.o);
    c.o.visibility = if (s.hidden) .hidden else .default;
    c.o.debug_lines = s.debug;
    var lines: Lines = .{ .pp = pp, .c = &c, .arena = arena.allocator() };
    c.paths = &lines.paths;
    // Without the tables an exception goes nowhere.
    if (s.o.exceptions) c.o.unwind_tables = true;
    // Nothing unwinds there, or only the engine.
    if (machine.isWasm(c.arch) or c.arch == .avr or c.arch.isBpf()) c.o.unwind_tables = false;
    // Windows finds its way there without tables, and only MinGW brings a library that reads some.
    if (c.arch == .x86 and c.format == .coff and !t.abi.isGnu()) c.o.unwind_tables = false;
    @import("protect.sig").set(&c, t) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else job.fail("-fstack-protector is not supported for this target", .{});
    var b: Backend = .{ .c = &c, .lines = &lines, .ehabi = if (!machine.isArm32(c.arch)) .none else if (s.o.exceptions or o.unwind_asked) .tables else .ends };
    const cpu: ?cxx.cpu.Cpu = if (c.arch == .x86_64 or c.arch == .aarch64) null else facts: {
        var k = machine.clobbers(c.arch, c.abi);
        if (o.general_only) k.sse = 0;
        break :facts .{
            .abi = c.abi,
            .first = machine.first(c.arch),
            .clobbers = .{ .gp = k.gp, .sse = k.sse },
            .halves_kept = k.sse & machine.saved(c.arch).sse,
            .stack_align = machine.stackAlign(c.arch),
            .vectors = c.arm.neon or c.ppc.altivec or c.features.avx or c.wasm.simd or (c.arch == .s390x and x.cpu.has(.s390x, .vx) and !o.general_only),
            .extends = machine.extends(c.arch),
            .extends_zero = machine.extendsZero(c.arch),
            .has_base = machine.base(c.arch) != null,
            .get_stack = machine.getStack(c.arch),
            .set_stack = machine.setStack(c.arch),
            .end_stack = machine.endStack(c.arch),
            .allocate = machine.allocate(c.arch, c.o.probe or c.format == .coff),
            .area = bpf_text.hasArea(&c),
            .kernel = c.isKernel(),
            .ctx = &b,
            .halves = Backend.halves,
            .threadLocal = Backend.threadLocal,
            .wasm = if (machine.isWasm(c.arch)) .{ .threads = c.hasThreads(), .sign = Backend.sign, .typeNumber = Backend.typeNumber } else null,
        };
    };
    // Enough for functions of 128,000 instructions at first: `writeFunction` of cxx/lower.sig.
    const mem = try job.gpa.alignedAlloc(u8, .@"16", @intCast(@min(in.part * (36 << 20), 16 * (36 << 20))));
    defer job.gpa.free(mem);
    // Without optimizing only for functions that are always copied.
    const copies = o.optimize or for (0..p.u.decls.len) |i| {
        const d = p.u.decl(@intCast(i));
        if (d.kind == .function and d.flags.always_inline) break true;
    } else false;
    const inlining = if (copies) try Reserved.take(job.gpa, 64 << 20) else mem[0..0];
    defer if (copies) Reserved.free(job.gpa, inlining);
    var tables = cxx.base.List([]const u8).init(a, 100_000) catch |e| return broken(job, e);
    var m: cxx.module.Module = cxx.module.Module.init(a, p, .{
        .o = .{
            .pic = c.o.pic,
            .pie = c.o.pie,
            .probe = c.o.probe,
            .signed_returns = c.o.branches.sign != .none,
            .optimize = o.optimize,
            .small = o.small,
            .function_sections = o.function_sections,
            .data_sections = o.data_sections,
            .omit_frame_pointer = o.omit_frame_pointer,
            .unwind_tables = c.o.unwind_tables,
            .ubsan = o.ubsan,
            .builtins = o.builtins,
            .tsan = o.tsan,
            .tls_model = if (o.tls_model) |k| switch (k) {
                .@"local-exec" => .local_exec,
                .@"initial-exec" => .initial_exec,
                .@"local-dynamic", .@"global-dynamic" => .dynamic,
            } else null,
            .coverage = o.coverage,
            .trap_overflow = o.trap_overflow,
            .wrapv = o.wrapv,
            .strict_align = o.strict_align,
            .hidden = s.hidden,
            .debug_lines = s.debug,
            .hosted = !x.freestanding,
            .inlining = o.inlining,
            .vectorize = o.vectorize and !o.general_only,
            // Without them no place but functions needs `endbr64`.
            .jump_tables = o.jump_tables and !(x.cpu.arch == .x86_64 and o.branches.landing),
            .off = o.off,
            .contract = if (pp.no_contract) .none else o.contract,
            .emulated_tls = o.emulated_tls,
            .common = s.common,
            .general_only = o.general_only,
            .soft = o.soft,
            .no_fsqrt = x.cpu.arch.isPowerpc() and !c.ppc.fsqrt,
            .implicit_float = o.implicit_float,
            .float_registers = if (!machine.isRiscV(c.arch)) 0 else if (c.riscv.d) 8 else if (c.riscv.f) 4 else 0,
            .microcontroller = c.arch == .thumb and !c.arm.thread_register,
            .doubles = if (!x.cpu.arch.isArm() or c.arm.fpu == .none) 0 else if (x.cpu.has(.arm, .d32)) 32 else 16,
            .mips_release = c.mips.release,
            .mips_nan2008 = c.mips.nan2008,
            .mips_floats = if (!x.cpu.arch.isMips() or job.target.abi.float() == .soft) .none else if (x.cpu.arch.isMips64() or c.mips.release == 6) .all else .even,
        },
        .debug = if (s.debug) .{
            .types = o.debug_types,
            .codeview = if (o.codeview) codeviewOf(c.arch) else null,
            .producer_version = job.version,
            .files = Lines.names,
            .version = o.dwarf,
            .directory = c.directory,
            .split = if (o.split) |name| .{ .name = name, .directory = c.directory } else null,
            .ctx = &lines,
            .place = Lines.place,
        } else null,
        .features = c.features,
        .x86 = cfront.vectors(&x.cpu, x.o.general_only),
        .lse = c.lse,
        .cpu = if (cpu) |*k| k else null,
        .protect = c.protect,
        .out = &c.out.writer,
        .mem = mem,
        // Text for people has them as numbers.
        .blocks = if (x.emit == .assembly) null else &tables,
        .inlining = inlining,
        .commit = Reserved.commit,
        .lto = .{
            .packages = job.packages,
            .archived = job.archived,
            .key = cfront.packageKey(job.target, &x.cpu, o),
            .write = o.lto and o.optimize,
        },
        .path = in.source,
        .sites = .{ .ctx = &lines, .place = Lines.site },
        .caps = scaled(cxx.module.Caps{}, in.part),
    }) catch |e| return broken(job, e);
    b.m = &m;
    c.owner = .{ .ctx = &b, .isOwn = Backend.isOwn, .isCode = Backend.isCode };
    c.header() catch return error.OutOfMemory;
    m.run(&b) catch |e| {
        if (b.no_memory or lines.no_memory) return error.OutOfMemory;
        switch (e) {
            error.NoSpace => return error.NoSpace,
            error.Unsupported => return job.fail("the code generator cannot compile '{s}' yet", .{in.source}),
            error.Invalid => return report(job, pp, p.u.log),
        }
    };
    sanitize.finish(&c, m.counted) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => job.fail("the code generator cannot compile '{s}' yet", .{in.source}),
    };
    m.finishText() catch |e| return switch (e) {
        error.NoSpace => if (lines.no_memory) error.OutOfMemory else error.NoSpace,
        error.Unsupported => job.fail("the code generator cannot compile '{s}' yet", .{in.source}),
        error.Invalid => report(job, pp, p.u.log),
    };
    @import("property.sig").note(&c) catch return error.OutOfMemory;
    if (machine.isWasm(c.arch)) wasm_text.end(&c) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => job.fail("the code generator cannot compile '{s}' yet", .{in.source}),
    };
    const text = c.out.written();
    if (o.general_only) try @import("driver.sig").checkGeneral(job, text);
    if (x.emit == .assembly) return cfront.writeOut(job, x.output, text);
    var types: Described = .{ .m = &m };
    var y = x.*;
    y.tables = tables.slice();
    return cfront.assembleModule(job, &y, text, null, if (c.isKernel()) .{ .ctx = &types, .run = Described.run } else null) catch |e| {
        if (types.full) return error.NoSpace;
        if (e == error.Failed) s.failed = true;
        return e;
    };
}
/// For the kernel: what the object says of the types of the program.
const Described = struct {
    m: *cxx.module.Module,
    /// There was no room for the layout of one.
    full: bool = false,

    fn run(ctx: *anyopaque, arena: Allocator, out: *@import("sig_asm").Output) error{ OutOfMemory, NoSpace }!?[]const u8 {
        const x: *Described = @ptrCast(@alignCast(ctx));
        return @import("bpf_types.sig").complete(x.m, arena, out) catch |e| {
            x.full = e == error.NoSpace;
            return e;
        };
    }
};

/// The processor as CodeView names it; null: one of which it knows nothing.
fn codeviewOf(arch: Module.Arch) ?@import("sig_pdb").cv.Cpu {
    return switch (arch) {
        .x86 => .x86,
        .x86_64 => .x64,
        .arm, .thumb => .arm,
        .aarch64 => .arm64,
        else => null,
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

    const At = struct { file: u32, line: u32 };

    fn find(x: *Lines, loc: u32) error{OutOfMemory}!?At {
        const f = x.pp.fileAt(loc) orelse return null;
        const at: usize = loc - f.base;
        const lines = x.pp.linesAt(f, x.pp.realLoc(loc));
        const name = x.pp.symbols.text(lines.name);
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
        const line = @as(i64, @intCast(lo)) + lines.delta;
        if (line <= 0) return null;
        const n = try x.known.getOrPut(x.arena, lines.name);
        if (!n.found_existing) {
            n.value_ptr.* = @intCast(x.paths.items.len);
            try x.paths.append(x.arena, try x.arena.dupe(u8, name));
        }
        return .{ .file = n.value_ptr.*, .line = @intCast(line) };
    }
    /// What CodeView calls the files.
    fn names(ctx: *anyopaque) []const []const u8 {
        const x: *Lines = @ptrCast(@alignCast(ctx));
        return x.c.spelled.items;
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
    /// For ubsan.sig: with the column, and the name as it was written.
    fn site(ctx: *anyopaque, loc: u32) opt.ubsan.Place {
        const x: *Lines = @ptrCast(@alignCast(ctx));
        const at = (x.find(loc) catch {
            // Seen after the function is made.
            x.no_memory = true;
            return .{};
        }) orelse return .{};
        const f = x.pp.fileAt(loc) orelse return .{};
        const here: usize = loc - f.base;
        const start = if (std.mem.findScalarLast(u8, f.src[0..here], '\n')) |i| i + 1 else 0;
        return .{ .path = x.pp.symbols.text(x.pp.linesAt(f, x.pp.realLoc(loc)).name), .line = at.line, .column = @intCast(here - start + 1) };
    }
};

const Backend = struct {
    c: *Module,
    lines: *Lines,
    no_memory: bool = false,
    ehabi: Function.Ehabi = .none,
    m: ?*const cxx.module.Module = null,

    /// See `isOwn` in more_text.sig.
    fn isOwn(ctx: *anyopaque, link: []const u8) bool {
        const b: *Backend = @ptrCast(@alignCast(ctx));
        const m = b.m orelse return false;
        const g = m.globals.at(m.links.get(m.u.symbols.find(link) orelse return false) orelse return false);
        if (g.kind != .function or !g.defined or g.binding == .weak or g.binding == .once) return false;
        return g.isLocal() or !m.o.pic or m.o.pie or g.visibility != .default;
    }

    fn isCode(ctx: *anyopaque, link: []const u8) bool {
        const b: *Backend = @ptrCast(@alignCast(ctx));
        const m = b.m orelse return false;
        const g = m.globals.at(m.links.get(m.u.symbols.find(link) orelse return false) orelse return false);
        return g.kind == .function;
    }

    fn invalid(b: *Backend, e: Module.Error) cxx.module.Error {
        return switch (e) {
            error.OutOfMemory => {
                b.no_memory = true;
                return error.Invalid;
            },
            // `Owner.library`: the front end has said why.
            error.Reported => error.Invalid,
            error.NoSpace => error.NoSpace,
            error.Unsupported => error.Unsupported,
        };
    }
    /// The symbols of the library's functions have the front end's numbers.
    const Owner = struct {
        m: *cxx.module.Module,
        arch: @FieldType(Module, "arch"),
        abi: opt.cabi.Abi,
        arm: Module.Arm,
        loong: Module.Loong,

        pub fn library(x: Owner, name: []const u8) Module.Error!u32 {
            return x.m.library(name) catch |e| switch (e) {
                error.NoSpace => error.NoSpace,
                error.Unsupported => error.Unsupported,
                error.Invalid => error.Reported,
            };
        }
    };
    fn halves(ctx: *anyopaque, m: *cxx.module.Module) cxx.module.Error!opt.ir.Halves {
        const b: *Backend = @ptrCast(@alignCast(ctx));
        const x: Owner = .{ .m = m, .arch = b.c.arch, .abi = b.c.abi, .arm = b.c.arm, .loong = .{ .d = b.c.loong.d and !b.c.o.soft and !b.c.o.soft_double } };
        return machine.halvesOf(x, m.u.target.isBig()) catch |e| return b.invalid(e);
    }
    fn threadLocal(ctx: *anyopaque, _: *cxx.module.Module, name: []const u8, model: cxx.cpu.Model) cxx.module.Error!cxx.cpu.Tls {
        const b: *Backend = @ptrCast(@alignCast(ctx));
        const x = machine.threadLocal(b.c, name, switch (model) {
            .local_exec => .@"local-exec",
            .initial_exec => .@"initial-exec",
            .dynamic => .@"global-dynamic",
        }) catch |e| return b.invalid(e);
        return .{ .text = x.text, .changed = .{ .gp = x.changed.gp, .sse = x.changed.sse }, .stack = x.stack };
    }

    /// WebAssembly: the types of functions, for `.functype`.
    fn sign(ctx: *anyopaque, name: []const u8, own: cxx.cpu.Signature, here: bool) cxx.module.Error!cxx.cpu.Signature {
        const b: *Backend = @ptrCast(@alignCast(ctx));
        const known = b.c.signatures.getPtr(name) orelse blk: {
            const kept = b.c.arena.dupe(u8, name) catch |e| return b.invalid(e);
            b.c.sign(kept, .{ .params = own.params, .ret = own.ret }) catch |e| return b.invalid(e);
            break :blk b.c.signatures.getPtr(kept).?;
        };
        if (here) known.here = true;
        return .{ .params = known.params, .ret = known.ret };
    }
    fn typeNumber(ctx: *anyopaque, own: cxx.cpu.Signature) cxx.module.Error!u32 {
        const b: *Backend = @ptrCast(@alignCast(ctx));
        return b.c.typeNumber(.{ .params = own.params, .ret = own.ret }) catch |e| return b.invalid(e);
    }

    pub fn object(_: *Backend, m: *cxx.module.Module, x: *const cxx.module.Object) cxx.module.Error!void {
        return m.writeObject(x);
    }
    pub fn function(b: *Backend, l: *cxx.lower.Lower, s: *opt.ir.Scratch) cxx.module.Error!void {
        b.c.why = null;
        b.c.problem = null;
        l.m.why = null;
        return b.write(l, s) catch |e| switch (e) {
            error.OutOfMemory => {
                b.no_memory = true;
                return error.Invalid;
            },
            // The front end says it, when it has tried all it can.
            error.Reported => {
                l.m.why = b.c.problem orelse return error.Invalid;
                return error.Unsupported;
            },
            error.NoSpace => error.NoSpace,
            error.Unsupported => {
                if (b.c.why) |why| l.m.why = b.c.fmtText("not supported on this processor: {s}", .{why}) catch |e2| return b.invalid(e2);
                return error.Unsupported;
            },
            error.Invalid => error.Invalid,
        };
    }
    fn write(b: *Backend, l: *cxx.lower.Lower, s: *opt.ir.Scratch) (Module.Error || error{Invalid})!void {
        const c = b.c;
        const from = l.g;
        // A function may say itself what the processor has.
        c.features = l.m.features;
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
        // The printers add functions of the library: they are gone before the next function.
        const known = c.syms.items.len;
        defer {
            c.syms.shrinkRetainingCapacity(known);
            c.sym_index.clearRetainingCapacity();
        }
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        // Only AVR's printer asks: for the others interrupts.sig of the front end writes the entry.
        const called: cxx.attr_more.Interrupt = if (from.what != .function) .no else if (l.u.linkageOf(from.decl)) |k| k.interrupt else .no;
        var g: Module.Global = .{
            .link = from.link,
            .static = from.isLocal(),
            .used = from.used,
            .weak = from.binding == .weak,
            .selectany = from.selectany,
            .dllexport = from.dllexport,
            .exported = if (l.u.target.isPrefixed() and !l.u.target.msvc() and from.link.len > 1 and from.link[0] == '_') from.link[1..] else "",
            .visibility = switch (from.visibility) {
                .hidden => .hidden,
                .protected => .protected,
                .none, .default => .default,
            },
            .section = from.section,
            .alignment = from.alignment,
            .force_align = if (from.what == .function) if (l.u.linkageOf(from.decl)) |k| k.force_align else false else false,
            .interrupt = called == .yes,
            .signal = called == .signal,
        };
        var to: Function = .{
            .m = c,
            .arena = arena.allocator(),
            .f = l.f,
            .g = &g,
            .abi = l.foreign orelse l.abi,
            .pops = l.pops,
            .ehabi = b.ehabi,
            .ret = l.ret,
            .va = .{ .on = l.va.on },
            .dynamic = l.dynamic or cxx.landing.byFrame(l),
            // After `setjmp` the function goes on at another place: `endbr64`.
            .volatile_locals = l.volatile_locals,
            .touched_gp = l.touched_gp,
            .touched_sse = l.touched_sse,
            .pad_symbol = l.pad_symbol,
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
        var pads: Function.Pads = .{ .head = "", .ctx = &table, .table = Table.write };
        defer pads.calls.deinit(c.gpa);
        if (cxx.landing.isNeeded(l)) {
            table.label = try cxx.landing.labelFor(l);
            pads.head = try cxx.landing.head(l, table.label);
            if (cxx.landing.inList(l)) pads.listed = table.label;
            to.pads = &pads;
        }
        switch (c.arch) {
            .x86_64 => try x86_64.write(&to, s),
            .aarch64 => try aarch64.write(&to, s),
            .x86 => try x86.write(&to, s),
            .riscv64, .riscv32, .loongarch64, .loongarch32 => try risc.write(&to, s),
            .arm, .thumb => try arm.write(&to, s),
            .mips, .mipsel, .mips64, .mips64el, .powerpc, .powerpc64, .powerpc64le => try more_text.write(&to, s),
            .s390x, .sparc64, .sparc => try z_text.write(&to, s),
            .m68k => try m68k_text.write(&to, s),
            .avr => try avr_text.write(&to, s),
            .bpfel, .bpfeb => try bpf_text.write(&to, s),
            .wasm32, .wasm64 => {
                try wasm_text.write(&to, s);
                try cxx.landing.writeActions(l);
            },
            else => return error.Unsupported,
        }
        if (from.selectany and c.format == .elf and from.section == null) try b.group(l, start);
        if (l.m.debug) |*d| {
            const r = c.ranges.items[ranges];
            // These registers have the same number in DWARF.
            const keeps: ?u32 = if (!to.dynamic) null else if (machine.base(c.arch)) |reg| reg else null;
            try d.function(l, .{ .start = r.start, .end = r.end, .keeps = keeps, .marks = to.marks.items, .points = to.points.items });
        }
    }
    /// Puts the line of its place in the source into every instruction, as the printers want it.
    fn locate(b: *Backend, l: *cxx.lower.Lower, to: *Function) Module.Error!void {
        const gpa = b.c.gpa;
        var known: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer known.deinit(gpa);
        var by_line: std.AutoHashMapUnmanaged(Function.Source, u32) = .empty;
        defer by_line.deinit(gpa);
        const spots = l.m.spots.slice();
        const vars = &l.f.vars;
        // With `on` the instructions have numbers for these places.
        for (0..if (vars.on) vars.places.len else l.f.n) |i| {
            const loc = if (vars.on) &vars.places[i] else &l.f.insts[i].loc;
            if (loc.* == 0) continue;
            const e = try known.getOrPut(gpa, loc.*);
            if (!e.found_existing) e.value_ptr.* = try b.lineOf(spots[loc.* - 1], to, &by_line);
            loc.* = e.value_ptr.*;
        }
        if (l.g.decl != cxx.base.none) to.first_loc = try b.lineOf(.{ .loc = l.u.decl(l.g.decl).loc, .block = 0 }, to, &by_line);
    }
    /// One more than an index in `locs`; 0: it is in no file.
    fn lineOf(b: *Backend, spot: cxx.lower.Spot, to: *Function, by_line: *std.AutoHashMapUnmanaged(Function.Source, u32)) Module.Error!u32 {
        const gpa = b.c.gpa;
        const at = try b.lines.find(spot.loc) orelse return 0;
        const x: Function.Source = .{ .file = at.file, .line = at.line, .scope = spot.block };
        const n = try by_line.getOrPut(gpa, x);
        if (!n.found_existing) {
            errdefer _ = by_line.remove(x);
            try to.locs.append(gpa, x);
            n.value_ptr.* = @intCast(to.locs.items.len);
        }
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

    fn write(ctx: *anyopaque, x: *const Function.Pads) Module.Error!void {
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

test "C as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try testTextAs(arena.allocator(), .c,
        \\#ifdef __STDC_VERSION__
        \\#error
        \\#endif
        \\#ifdef __cplusplus
        \\#error
        \\#endif
        \\int one();
        \\main(a, b) char **b; { return one(a, 2.0) + undeclared(b); }
        \\
    , "x86_64-linux-gnu", &.{ "-std=gnu89", "-S", "-O1" });
    for ([_][]const u8{ "main:", "call", "one", "undeclared" }) |part| try std.testing.expect(std.mem.find(u8, text, part) != null);
    try std.testing.expectEqual(Standard{ 11, .c99 }, standardOfC("gnu99").?);
    try std.testing.expectEqual(@as(?Standard, null), standardOfC("c++20"));
}

test "floats of kernels in general registers" {
    const source =
        \\typedef __builtin_va_list list;
        \\#if defined __SSE__ || defined __SSE2__ || defined __ARM_NEON || defined __ARM_FP
        \\#error
        \\#endif
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\struct mixed { double a; int b; };
        \\struct big { long v[6]; } from, to;
        \\double add(double a, double b) { return a * b + 1.5; }
        \\float less(float a, float b) { return a < b ? -a : b; }
        \\unsigned long whole(double a) { return (unsigned long)a; }
        \\double from_whole(unsigned long a) { return a; }
        \\struct mixed twice(struct mixed x) { x.a += x.a; x.b++; return x; }
        \\double sum(int n, ...) { list ap; double r = 0; __builtin_va_start(ap, n); while (n--) r += __builtin_va_arg(ap, double); __builtin_va_end(ap); return r; }
        \\double call(double x) { struct mixed m = { x, 2 }; m = twice(m); to = from; return sum(3, m.a, x, 2.0) + less(1, (float)x); }
        \\#if !defined __i386__ && !defined __PPC__
        \\long double same(long double x) { return x; }
        \\#endif
        \\void save(void *p) {
        \\#ifdef __aarch64__
        \\  __asm__ volatile("str q0, [%0]" : : "r"(p) : "memory");
        \\#elif defined __riscv
        \\  __asm__ volatile("fence" : : "r"(p) : "memory");
        \\#elif defined __loongarch__
        \\  __asm__ volatile("dbar 0" : : "r"(p) : "memory");
        \\#elif defined __mips__
        \\  __asm__ volatile("sync" : : "r"(p) : "memory");
        \\#elif defined __PPC__ || defined __sparc__ || defined __m68k__
        \\  __asm__ volatile("nop" : : "r"(p) : "memory");
        \\#elif defined __s390x__
        \\  __asm__ volatile("bcr 15, 0" : : "r"(p) : "memory");
        \\#else
        \\  __asm__ volatile("movups %%xmm0, (%0)" : : "r"(p) : "memory");
        \\#endif
        \\}
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "x86_64-freestanding", "x86-freestanding", "aarch64-freestanding", "x86_64-uefi-sf" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        for ([_]cfront.Language{ .c, .cpp }) |language| {
            errdefer std.debug.print("{s} {s} {t}\n", .{ triple, level, language });
            // The compiler itself looks for other registers in the text, outside of `asm`.
            try expectParts(try testTextAs(a, language, source, triple, &.{ "-S", level }), &.{ "add", "__muldf3", "__adddf3", "__fixdfdi", "__floatdidf" });
            _ = try testTextAs(a, language, source, triple, &.{ "-c", level });
        }
    };
    // How floats are passed, and what the processor computes itself, are two things there. A
    // soft ABI takes the registers away, but whoever asks for them has them.
    const Case = struct { system: []const u8, says: []const u8, own: enum { nothing, float, both } };
    for ([_]Case{
        .{ .system = "riscv64-freestanding", .says = "__riscv_soft", .own = .nothing },
        .{ .system = "riscv64-freestanding baseline+f", .says = "__riscv_soft", .own = .float },
        .{ .system = "riscv64-freestanding baseline+d", .says = "__riscv_soft", .own = .both },
        .{ .system = "riscv64-freestanding-f32", .says = "__riscv_single", .own = .float },
        .{ .system = "riscv64-freestanding-f32 baseline+d", .says = "__riscv_single", .own = .both },
        .{ .system = "riscv32-freestanding", .says = "__riscv_soft", .own = .nothing },
        .{ .system = "riscv32-freestanding baseline+f", .says = "__riscv_soft", .own = .nothing },
        .{ .system = "riscv32-freestanding baseline+d", .says = "__riscv_soft", .own = .nothing },
        .{ .system = "riscv32-freestanding-f32", .says = "__riscv_single", .own = .float },
        .{ .system = "riscv32-freestanding-f32 baseline+d", .says = "__riscv_single", .own = .float },
        .{ .system = "loongarch64-freestanding", .says = "__loongarch_soft", .own = .nothing },
        .{ .system = "loongarch64-freestanding baseline+f", .says = "__loongarch_soft", .own = .float },
        .{ .system = "loongarch64-freestanding baseline+d", .says = "__loongarch_soft", .own = .both },
        .{ .system = "loongarch64-freestanding-f32", .says = "__loongarch_single", .own = .float },
        .{ .system = "loongarch64-freestanding-f32 baseline+d", .says = "__loongarch_single", .own = .both },
        .{ .system = "mips-linux-musleabi", .says = "__mips_soft", .own = .nothing },
        .{ .system = "mipsel-linux-musleabi", .says = "__mips_soft", .own = .nothing },
        .{ .system = "mips64-linux-muslsf", .says = "__mips_soft", .own = .nothing },
        .{ .system = "mips64el-freestanding-sf", .says = "__mips_soft", .own = .nothing },
        .{ .system = "powerpc-linux-musleabi", .says = "soft_one", .own = .nothing },
        .{ .system = "powerpc64-linux-muslsf", .says = "soft_one", .own = .nothing },
        .{ .system = "powerpc64le-linux-muslsf", .says = "soft_one", .own = .nothing },
        .{ .system = "sparc-freestanding", .says = "soft_one", .own = .nothing },
        .{ .system = "sparc-freestanding-sf baseline+v9", .says = "soft_one", .own = .nothing },
        .{ .system = "sparc64-freestanding", .says = "soft_one", .own = .nothing },
        .{ .system = "s390x-freestanding", .says = "soft_other", .own = .nothing },
        .{ .system = "m68k-freestanding", .says = "soft_other", .own = .nothing },
    }) |x| for ([_][]const u8{ "-O0", "-O2" }) |level| for ([_]cfront.Language{ .c, .cpp }) |language| {
        errdefer std.debug.print("{s} {s} {t}\n", .{ x.system, level, language });
        const more = "float times(float a, float b) { return a * b; }\nlong long far(float a) { return (long long)a; }\nfloat near(long long a) { return (float)a; }\n" ++
            "#if defined __riscv_float_abi_soft\n#define KIND __riscv_soft\n#elif defined __riscv_float_abi_single\n#define KIND __riscv_single\n" ++
            "#elif defined __loongarch_soft_float\n#define KIND __loongarch_soft\n#elif defined __loongarch_single_float\n#define KIND __loongarch_single\n" ++
            "#elif defined __mips_soft_float && !defined __mips_hard_float\n#define KIND __mips_soft\n" ++
            "#elif defined _SOFT_FLOAT\n#define KIND soft_one\n#elif (defined __s390x__ && !defined __VX__) || (defined __m68k__ && !defined __HAVE_68881__)\n#define KIND soft_other\n#endif\n" ++
            "extern int KIND;\nint KIND = 1;\n";
        // There is no way up from a function on M68k.
        const plain: []const u8 = if (starts(u8, x.system, "m68k")) "-fno-exceptions" else "-O1";
        const text = try testTextAs(a, language, source ++ more, x.system, &.{ "-S", plain, level });
        try expectParts(text, &.{ "add:", x.says });
        try std.testing.expectEqual(x.own != .both, std.mem.find(u8, text, "__muldf3") != null);
        try std.testing.expectEqual(x.own == .nothing, std.mem.find(u8, text, "__mulsf3") != null);
        _ = try testTextAs(a, language, source ++ more, x.system, &.{ "-c", plain, level });
    };
    // Two doubles come back in $2 to $5 there: more than the optimizer has names for.
    const twins =
        \\_Complex double other(_Complex double), (*far)(_Complex double);
        \\_Complex double twice(_Complex double x) { return other(x) + x; }
        \\_Complex double again(void) { return far(1.0); }
        \\_Complex float small(_Complex float x) { return x + x; }
        \\long double wide(long double x, int n) { return x * n; }
        \\
    ;
    for ([_][]const u8{ "mips-linux-musleabi", "mipsel-linux-musleabi" }) |triple| for ([_][]const []const u8{ &.{ "-S", "-O0" }, &.{ "-S", "-O2" }, &.{ "-S", "-O2", "-fPIC" } }) |level| {
        try expectParts(try testTextAs(a, .c, twins, triple, level), &.{ "twice:", "jalr $25", "sw $2, 0($16)", "sw $5, 12($16)", "__adddf3", "__addsf3", "__muldf3" });
        _ = try testTextAs(a, .c, twins, triple, &.{ "-c", "-O2" });
    };
    try expectParts(try testTextAs(a, .c, twins, "mips64-linux-muslsf", &.{ "-S", "-O2" }), &.{ "twice:", "__adddf3", "__multf3" });
    try expectParts(try testTextAs(a, .c, twins, "sparc-freestanding", &.{ "-S", "-O2" }), &.{ "twice:", "__adddf3", "__addsf3", "__multf3" });
    _ = try testTextAs(a, .c, twins, "sparc-freestanding", &.{ "-c", "-O2" });
    // Long doubles of 80 bits: functions that take two registers of a struct, or words on the stack.
    const long =
        \\long double all(long double a, long double b) { return (a + b) * a / (a - b); }
        \\int order(long double a, long double b) { return (a < b) + 2 * (a == b) + 4 * !a; }
        \\long double from(int a, unsigned long long b, float c, double d) { return (long double)a + b + c + d; }
        \\int small(long double a) { return a; }
        \\unsigned long long large(long double a) { return a; }
        \\double shorter(long double a) { return a; }
        \\_Bool some(long double a) { return a; }
        \\_Complex long double both(_Complex long double a) { return a * a; }
        \\
    ;
    for ([_][]const u8{ "x86_64-freestanding", "x86-freestanding" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        try expectParts(try testTextAs(a, .c, long, triple, &.{ "-S", level }), &.{ "__addxf3", "__mulxf3", "__divxf3", "__ltxf2", "__floatsixf", "__floatundixf", "__extendsfxf2", "__extenddfxf2", "__fixxfsi", "__fixunsxfdi", "__truncxfdf2" });
        _ = try testTextAs(a, .c, long, triple, &.{ "-c", level });
    };
    // Without multiplications either, and those of 64 bits from halves.
    const product = "long times(long a, long b) { return a * b; } unsigned part(unsigned a, unsigned b) { return a / b % 10; } long long far(long long a, long long b) { return a * b; }\n";
    try expectParts(try testTextAs(a, .c, product, "riscv32-freestanding rv32i", &.{ "-S", "-O2" }), &.{ "__mulsi3", "__udivsi3", "__muldi3" });
    try expectParts(try testTextAs(a, .c, product, "riscv64-freestanding rv64i", &.{ "-S", "-O2" }), &.{ "__muldi3", "__udivsi3" });
}

test "C for other systems and processors" {
    const source =
        \\#if defined __AVR__ && (__SIZEOF_INT__ != 2 || __AVR_ARCH__ != 5 || !defined __AVR_ATmega328P__)
        \\#error
        \\#endif
        \\#if defined __STDC_HOSTED__ && defined _GNU_SOURCE
        \\#error
        \\#endif
        \\typedef __SIZE_TYPE__ size;
        \\struct pair { long a; char b; };
        \\int add(int a, int b) { return a + b; }
        \\int other(int), number = 7, room[20];
        \\size length(const char *s) { size n = 0; while (s[n]) n++; return n; }
        \\long times(long a, long b) { return a * b; }
        \\double over(double a, double b) { return a / b; }
        \\long long wide(long long a, int n) { return a << n; }
        \\int take(struct pair p) { return p.b + (int)p.a; }
        \\int sum(int n) { struct pair p = { n, 3 }; int t[8]; for (int i = 0; i < 8; i++) t[i] = other(i); return t[n & 7] + take(p) + number + room[n]; }
        \\#ifndef KERNEL
        \\int (*const table[2])(int, int) = { add, add };
        \\int call(int k) { return table[k & 1](k, 2); }
        \\#endif
        \\#ifdef __i386__
        \\__attribute__((stdcall)) int seen(int a, short b) { return a - b; }
        \\__attribute__((fastcall)) int quick(int a, int b, int c) { return a - b + c; }
        \\__attribute__((dllexport)) int shown(void) { return seen(1, 2) + quick(3, 4, 5); }
        \\#endif
        \\#ifdef __UEFI__
        \\size first(size a) { return a; }
        \\#endif
        \\
    ;
    const kernel =
        \\static unsigned long (*const clock)(void) = (void *)5;
        \\__attribute__((section("socket"))) int go(void *ctx) { return clock() & 1; }
        \\
    ;
    const Want = struct { []const u8, []const []const u8 };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Want{
        .{ "x86_64-freebsd", &.{ "add:", "table:" } },
        .{ "aarch64-netbsd", &.{ "add:", "table:" } },
        .{ "x86_64-openbsd", &.{ "add:", "table:" } },
        .{ "x86_64-freestanding", &.{ "add:", "table:" } },
        .{ "thumb-freestanding-eabihf", &.{ "add:", "table:" } },
        .{ "riscv32-freestanding", &.{ "add:", "table:" } },
        .{ "loongarch32-freestanding", &.{ "add:", "table:" } },
        .{ "x86_64-uefi", &.{ "add:", "%rcx" } },
        .{ "aarch64-uefi", &.{ "add:", "table:" } },
        .{ "aarch64-ios", &.{"_add:"} },
        .{ "x86-windows-gnu", &.{ "_add:", "_seen@8", "@quick@12", "-export:shown" } },
        .{ "avr-freestanding", &.{ "gs(add)", "__mulsi3", "__divsf3" } },
        .{ "wasm64-freestanding", &.{ ".functype length (i64) -> (i64)", "table:" } },
        .{ "bpfel-solana", &.{ "add:", "__divdf3" } },
    }) |x| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        errdefer std.debug.print("{s} {s}\n", .{ x[0], level });
        try expectParts(try testTextAs(a, .c, source, x[0], &.{ "-S", level }), x[1]);
        const bytes = try testTextAs(a, .c, source, x[0], &.{ "-c", level });
        try std.testing.expect(bytes.len != 0);
    };
    // The number is a part of the instruction.
    try expectParts(try testTextAs(a, .c, kernel, "bpfel-freestanding", &.{ "-S", "-O2" }), &.{ "go:", "0x0000000500000085" });
}

test "the preprocessor of C and assembly" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const triple = "x86_64-linux-gnu";
    const source = "#define HERE(x) x /* gone */ + 1\n#define GONE 1\n#undef GONE\nint a = HERE(2); // says\n";
    const all = try testTextAs(a, .c, source, triple, &.{ "-E", "-dM", "-DGIVEN=5" });
    try expectParts(all, &.{ "#define HERE(x) x + 1\n", "#define GIVEN 5\n", "#define __x86_64__ 1\n" });
    try std.testing.expect(std.mem.find(u8, all, "GONE") == null and std.mem.find(u8, all, "int a") == null);
    try expectParts(try testTextAs(a, .c, source, triple, &.{ "-E", "-dD" }), &.{ "#define HERE(x) x + 1\n", "#undef GONE\n", "int a = 2 + 1;" });
    const plain = try testTextAs(a, .c, source, triple, &.{ "-E", "-P" });
    try std.testing.expect(std.mem.find(u8, plain, "int a = 2 + 1;") != null and std.mem.findScalar(u8, plain, '#') == null);
    try expectParts(try testTextAs(a, .c, source, triple, &.{ "-E", "-C" }), &.{"// says"});
    const bare = try testTextAs(a, .c, "__x86_64__ __STDC__ GIVEN\n", triple, &.{ "-E", "-P", "-undef", "-DGIVEN=7" });
    try expectParts(bare, &.{ "__x86_64__", "7" });
    // A file for assembly: lines stay lines, and `#` may begin a comment.
    const assembly =
        \\#ifndef __ASSEMBLER__
        \\#error
        \\#endif
        \\#define FUNC(name) .globl name; name:
        \\#define NOTHING
        \\  .text
        \\NOTHING FUNC(first)
        \\  movl $1, %eax # it's a comment
        \\  ret
        \\
    ;
    const text = try testTextAs(a, .assembly_with_cpp, assembly, triple, &.{ "-S" });
    try expectParts(text, &.{ "first", ":", "movl $1, %eax" });
    try std.testing.expect(std.mem.find(u8, text, "NOTHING") == null);
    try std.testing.expect(starts(u8, try testTextAs(a, .assembly_with_cpp, assembly, triple, &.{ "-c" }), "\x7fELF"));
}

test "what C says of systems" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectParts(try testTextAs(a, .c, "int shared[3]; int own = 1;\n", "x86_64-linux-gnu", &.{ "-S", "-fcommon" }), &.{ "\t.comm shared, 12, ", "own:" });
    const small = "enum e { one, two }; _Static_assert(sizeof(enum e) == 1 && sizeof(L'a') == 2, \"\"); int f(void) { return two; }\n";
    try expectParts(try testTextAs(a, .c, small, "x86_64-linux-gnu", &.{ "-S", "-fshort-enums", "-fshort-wchar" }), &.{"f:"});
    const handler = "extern int count; __attribute__((interrupt)) void tick(void *frame) { count++; }\n";
    try expectParts(try testTextAs(a, .c, handler, "x86_64-freestanding", &.{ "-S", "-O2", "-mgeneral-regs-only" }), &.{ "tick:", "iretq" });
    try expectParts(try testTextAs(a, .c, "extern int count; __attribute__((interrupt)) void tick(void) { count++; }\n", "riscv64-freestanding", &.{ "-S", "-O2" }), &.{ "tick:", "mret" });
    const quiet = "extern int count; __attribute__((interrupt)) void tick(void) { count++; }\n__attribute__((interrupt(\"SWI\"))) void call(void) { count++; }\n";
    try expectParts(try testTextAs(a, .c, quiet, "arm-freestanding-eabi", &.{ "-S", "-O2" }), &.{ "tick:", "sub lr, lr, #4", "subs pc, lr, #0", "call:" });
    const line = "extern int count; __attribute__((interrupt(\"vector=hw1\"))) void tick(void) { count++; }\n";
    try expectParts(try testTextAs(a, .c, line, "mipsel-linux-musleabihf", &.{ "-S", "-O2" }), &.{ "tick:", "ins $27, $0, 8, 4", "eret" });
    const device = "extern int count; __attribute__((signal)) void __vector_1(void) { count++; }\nconst __attribute__((progmem)) char table[] = { 1, 2 };\n";
    try expectParts(try testTextAs(a, .c, device, "avr-freestanding", &.{ "-S", "-O2" }), &.{ "__vector_1:", ".word 0x9518", ".progmem.data" });
}

test "the generic functions of C" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const include = "lib/libc/include/";
    _ = try testTextAs(arena.allocator(), .c,
        \\#include <tgmath.h>
        \\_Static_assert(sizeof(sin(1.0f)) == sizeof(float) && sizeof(sin(1)) == sizeof(double), "");
        \\_Static_assert(sizeof(sqrt(1.0L)) == sizeof(long double) && sizeof(pow(1.0f, 2.0)) == sizeof(double), "");
        \\float f(float x) { return cos(x) + fmax(x, 1.0f); }
        \\double _Complex g(double _Complex x) { return exp(x) + sqrt(x); }
        \\double h(int n, double y) { return atan2(n, y) + creal(g(y)); }
        \\
    , "x86_64-linux-musl", &.{ "-c", "-isystem", "lib/include", "-isystem", include ++ "x86_64-linux-musl", "-isystem", include ++ "generic-musl" });
}

test "C for PowerPC with the GNU library: long double" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "extern long double sinl(long double);\nstruct all { long double x; int n; };\n";
    // Two of `double`: 0.1L is not the first of them alone.
    try expectParts(try testTextAs(a, .c, "long double tenth = 0.1L; int digits = __LDBL_MANT_DIG__;\n", "powerpc-linux-gnu", &.{ "-S", "-O2" }), &.{ "tenth:", "0x3fb999999999999a", "0xbc5999999999999a" });
    try expectParts(try testTextAs(a, .c, head ++ "int f(struct all *p) { return p->n + sizeof(*p); }\n", "powerpc-linux-gnu", &.{ "-S", "-O2" }), &.{"f:"});
    // There the address of a function is that of a description.
    try expectParts(try testTextAs(a, .c, "int f(void) { return 1; }\nint (*g)(void) = f;\nint h(void) { return g(); }\n", "powerpc64-linux-gnu", &.{ "-S", "-O2" }), &.{ ".section .opd,\"aw\"", "f:\n\t.quad .Lfunc_begin", ", .TOC.@tocbase, 0\n\t.previous\n.Lfunc_begin",
        // ld 2, 40(1)
        "\t.long 0xe8410028\n" });
    try expectParts(try testTextAs(a, .c, head ++ "int f(struct all *p) { return p->n + sizeof(*p); }\n", "powerpc64le-linux-gnu", &.{ "-S", "-O2" }), &.{"f:"});
    try expectParts(try testTextAs(a, .c, head ++ "double f(double x) { return sinl(x); }\n", "powerpc64le-linux-gnu", &.{ "-S", "-O2" }), &.{"bl sinl"});
}

test "more room for everything" {
    const caps = scaled(cxx.unit.Caps{}, 16);
    try std.testing.expectEqual(2 * (cxx.unit.Caps{}).trees, caps.trees);
    try std.testing.expectEqual(2 * (cxx.unit.Caps{}).types.types, caps.types.types);
}

/// What `source` becomes with these options, as text; the messages when it cannot.
fn testText(arena: Allocator, source: []const u8, triple: []const u8, extra: []const []const u8) ![]const u8 {
    return testTextAs(arena, .cpp, source, triple, extra);
}
fn testTextAs(arena: Allocator, language: cfront.Language, source: []const u8, triple: []const u8, extra: []const []const u8) ![]const u8 {
    return testSaidAs(arena, language, source, triple, extra, null);
}
fn testSaid(arena: Allocator, source: []const u8, triple: []const u8, extra: []const []const u8, said: ?[]const []const u8) ![]const u8 {
    return testSaidAs(arena, .cpp, source, triple, extra, said);
}

/// `said`: a part of every message.
fn testSaidAs(arena: Allocator, language: cfront.Language, source: []const u8, triple: []const u8, extra: []const []const u8, said: ?[]const []const u8) ![]const u8 {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.cpp", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "head er.h", .data = "#define TWO 2\n" });
    const dir = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}", .{&tmp.sub_path});
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var diags: std.sig.system.ResolveTargetDiagnostics = .none;
    // A processor may stand behind it. AVR has no usual one.
    var words = std.mem.splitScalar(u8, triple, ' ');
    const system = words.first();
    const query: std.Target.Query = try .parse(.{ .arch_os_abi = system, .cpu_features = words.next() orelse if (starts(u8, triple, "avr-")) "atmega328p" else null });
    var target = try std.sig.system.resolveTargetQuery(io, arena, query, &diags);
    if (std.mem.find(u8, source, "wasm_simd128.h") != null) for ([_]std.Target.wasm.Feature{ .simd128, .relaxed_simd }) |f| target.cpu.features.addFeature(@backingInt(f));
    // As processors with ARMv8 have it.
    if (std.mem.find(u8, source, "arm_neon.h") != null and target.cpu.arch.isArm()) {
        for ([_]std.Target.arm.Feature{ .neon, .v8, .fp_armv8 }) |f| target.cpu.features.addFeature(@backingInt(f));
        target.cpu.features.populateDependencies(target.cpu.arch.allFeaturesList());
    }
    var j: Job = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = io,
        .environ_map = &env,
        .target = &target,
        .lib_dir = "lib",
        .language = language,
        .args = try std.mem.concat(arena, []const u8, &.{ &.{ try std.fmt.allocPrint(arena, "{s}/a.cpp", .{dir}), "-nostdinc", "-MD", "-MF", try std.fmt.allocPrint(arena, "{s}/a.d", .{dir}), "-o", try std.fmt.allocPrint(arena, "{s}/out", .{dir}) }, extra }),
    };
    cfront.compile(&j) catch |e| {
        for (j.messages.items) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
        return e;
    };
    if (said) |parts| {
        if (parts.len != j.messages.items.len) for (j.messages.items) |m| std.debug.print("{t}: {s}\n", .{ m.kind, m.text });
        try std.testing.expectEqual(parts.len, j.messages.items.len);
        for (parts, j.messages.items) |part, m| try std.testing.expect(m.kind == .warning and m.line != 0 and std.mem.find(u8, m.text, part) != null);
    }
    const list = try tmp.dir.readFileAlloc(io, "a.d", arena, .unlimited);
    try std.testing.expect(std.mem.find(u8, list, "a.cpp") != null);
    return tmp.dir.readFileAlloc(io, "out", arena, .unlimited);
}

test "C++ to text: reports of what is undefined, ThreadSanitizer, coverage" {
    const source =
        \\struct s { int a, b; int f() { return b; } };
        \\struct v { virtual ~v(); virtual int f(); int n; };
        \\struct w : v { w(); int f() override; };
        \\w::w() {}
        \\enum e { one = 1, two = 2 };
        \\void may();
        \\int sum(int a, int b) { return a + b; }
        \\int quotient(int a, int b) { return a / b; }
        \\int left(int a, int n) { return a << n; }
        \\int pick(int k) { static int t[4]; return t[k]; }
        \\int member(s *p) { return p->b; }
        \\int method(s *p) { return p->f(); }
        \\bool truth(bool *p) { return *p; }
        \\e choice(e *p) { return *p; }
        \\int whole(double d) { return (int)d; }
        \\int opposite(int a) { return -a; }
        \\int *next(int *p, long n) { return p + n; }
        \\int missing(int a) { if (a) return 1; }
        \\void never() { __builtin_unreachable(); }
        \\void full(char *) __attribute__((nonnull));
        \\void give(char *p) { full(p); }
        \\int &bind(int *p) { return *p; }
        \\template <class T> __attribute__((no_sanitize("signed-integer-overflow"))) T plain(T a, T b) { return a * b; }
        \\int use(int a) { return plain(a, a); }
        \\int which(int a) { switch (a) { case 1: may(); return 3; case 7: return 4; } return a == 9; }
        \\
    ;
    const has = struct {
        fn all(text: []const u8, words: []const []const u8) !void {
            for (words) |word| std.testing.expect(std.mem.find(u8, text, word) != null) catch |err| {
                std.debug.print("no {s}\n", .{word});
                return err;
            };
        }
    }.all;
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-macos-none", "riscv64-linux-musl" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try testText(a, source, triple, &.{ level, "-S", "-fsanitize=undefined" });
        try has(text, &.{
            "__ubsan_handle_add_overflow",     "__ubsan_handle_divrem_overflow", "__ubsan_handle_shift_out_of_bounds", "__ubsan_handle_out_of_bounds",  "__ubsan_handle_type_mismatch_v1",    "__ubsan_handle_load_invalid_value",
            "__ubsan_handle_float_cast_overflow", "__ubsan_handle_negate_overflow", "__ubsan_handle_pointer_overflow", "__ubsan_handle_missing_return", "__ubsan_handle_builtin_unreachable", "__ubsan_handle_nonnull_arg",
        });
        try std.testing.expect(std.mem.find(u8, text, "mul_overflow") == null);
        const traps = try testText(a, source, triple, &.{ level, "-S", "-fsanitize=undefined", "-fsanitize-trap=undefined" });
        try std.testing.expect(std.mem.find(u8, traps, "__ubsan") == null);
        try has(try testText(a, source, triple, &.{ level, "-S", "-fexceptions", "-fsanitize=thread" }), &.{ "__tsan_init", "__tsan_func_entry", "__tsan_func_exit", "__tsan_vptr_update", "__tsan_unaligned_read4" });
        try has(try testText(a, source, triple, &.{ level, "-S", "-fsanitize=fuzzer-no-link" }), &.{ "__sancov_cntrs", "__sancov_pcs1" });
        try has(try testText(a, source, triple, &.{ level, "-S", "-fsanitize-coverage=trace-pc-guard,trace-cmp" }), &.{ "__sanitizer_cov_trace_pc_guard_init", "__sancov_guards", "__sanitizer_cov_trace_switch", "__sanitizer_cov_trace_const_cmp4" });
        for ([_][]const u8{ "-fsanitize=undefined,thread", "-fsanitize=fuzzer-no-link", "-fsanitize-coverage=trace-pc-guard,trace-cmp" }) |arg| _ = try testText(a, source, triple, &.{ level, "-c", arg });
    };
}

test "C++ to text: too small, null and askew for new, casts and the C library" {
    const Want = struct { source: []const u8, reports: []const u8, level: []const u8 = "-O2", there: bool = true };
    const head =
        \\using n = decltype(sizeof 0);
        \\inline void *operator new(n, void *p) noexcept { return p; }
        \\extern "C" void *memcpy(void *, const void *, n);
        \\struct a { int x; a(); }; struct b { int y; }; struct both : a, b { int z; both(); };
        \\extern "C" char room[];
        \\
    ;
    // Only the check in question is on, so its call is the only one there can be.
    for ([_]struct { Want, []const u8 }{
        .{ .{ .source = "a *f(void *p) { return new (p) a; }", .reports = "type_mismatch_v1", .level = "-O0" }, "null" },
        .{ .{ .source = "a *f(void *p) { return new (p) a; }", .reports = "type_mismatch_v1", .level = "-O0" }, "alignment" },
        .{ .{ .source = "a *f() { return new a; }", .reports = "type_mismatch_v1", .level = "-O0", .there = false }, "null" },
        .{ .{ .source = "void g(void *); void f() { char s[4]; g(new (s) both); }", .reports = "type_mismatch_v1" }, "object-size" },
        .{ .{ .source = "void g(void *); void f() { char s[12]; g(new (s) both); }", .reports = "type_mismatch_v1", .there = false }, "object-size" },
        .{ .{ .source = "void g(void *); void f() { char s[4]; g(new (s) both); }", .reports = "type_mismatch_v1", .level = "-O0", .there = false }, "object-size" },
        .{ .{ .source = "int f() { static int s[2]; return *(int *)((char *)s + 6); }", .reports = "type_mismatch_v1" }, "object-size" },
        .{ .{ .source = "int f() { static int s[2]; return *(int *)((char *)s + 4); }", .reports = "type_mismatch_v1", .there = false }, "object-size" },
        .{ .{ .source = "both *f(b *p) { return static_cast<both *>(p); }", .reports = "type_mismatch_v1", .level = "-O0" }, "alignment" },
        // Null becomes null.
        .{ .{ .source = "both *f(b *p) { return static_cast<both *>(p); }", .reports = "type_mismatch_v1", .level = "-O0", .there = false }, "null" },
        .{ .{ .source = "b *f(both *p) { return p; }", .reports = "type_mismatch_v1", .level = "-O0", .there = false }, "alignment" },
        .{ .{ .source = "int f() { static b s; return static_cast<both &>(s).z; }", .reports = "type_mismatch_v1" }, "object-size" },
        .{ .{ .source = "void f(char *p) { memcpy(room, p, 8); }", .reports = "nonnull_arg", .level = "-O0" }, "nonnull-attribute" },
        .{ .{ .source = "void f(char *p, n k) { __builtin_memcpy(p, room, k); }", .reports = "nonnull_arg", .level = "-O0" }, "nonnull-attribute" },
        .{ .{ .source = "void f(char *p) { memcpy(room, p, 0); }", .reports = "nonnull_arg", .level = "-O0", .there = false }, "nonnull-attribute" },
    }) |x| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const al = arena.allocator();
        const text = try testText(al, try std.fmt.allocPrint(al, "{s}{s}\n", .{ head, x[0].source }), "x86_64-linux-musl", &.{ x[0].level, "-S", try std.fmt.allocPrint(al, "-fsanitize={s}", .{x[1]}) });
        std.testing.expect((std.mem.find(u8, text, x[0].reports) != null) == x[0].there) catch |err| {
            std.debug.print("{s} {s}\n", .{ x[1], x[0].source });
            return err;
        };
    }
}
test "C++ to text: functions that return twice, variables of a thread" {
    const source =
        \\extern "C" int setjmp(long *);
        \\extern "C" int again(long *) __attribute__((returns_twice));
        \\void work(int &);
        \\int caught(long *b) { int n = 1; if (setjmp(b)) return n; n = 2; work(n); return 0; }
        \\int twice(long *b) { volatile int n = 1; if (again(b)) return n; return 0; }
        \\__thread int plain;
        \\__attribute__((tls_model("initial-exec"))) __thread int near;
        \\int *first() { return &plain; }
        \\int *second() { return &near; }
        \\void *pointer() { return __builtin_thread_pointer(); }
        \\
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(a, source, "x86_64-linux-musl", &.{ level, "-S", "-fPIC" });
        for ([_][]const u8{ "plain@TLSGD", "near@GOTTPOFF", "%fs:0", "setjmp", "again" }) |word| try std.testing.expect(std.mem.find(u8, text, word) != null);
        try std.testing.expect(std.mem.find(u8, text, "near@TLSGD") == null);
        const all = try testText(a, source, "x86_64-linux-musl", &.{ level, "-S", "-fPIC", "-ftls-model=initial-exec" });
        try std.testing.expect(std.mem.find(u8, all, "@TLSGD") == null);
        for ([_][]const u8{ "aarch64-linux-musl", "riscv64-linux-musl", "loongarch64-linux-musl", "s390x-linux-musl" }) |triple| _ = try testText(a, source, triple, &.{ level, "-c" });
    }
}

test "C++ warnings of a file that is good" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source = "int f(int x) { int unused = 1; if (x) return 1; }\n#warning here\n";
    _ = try testSaid(arena.allocator(), source, "x86_64-linux-musl", &.{"-O2"}, &.{ "here", "not on every way" });
    _ = try testSaid(arena.allocator(), source, "x86_64-linux-musl", &.{ "-O2", "-Wall", "-Wno-return-type", "-Wno-such-thing" }, &.{ "here", "'unused'" });
}

const test_source =
    \\#include "head er.h"
    \\struct A { virtual int f() { return TWO; } virtual ~A(); int n = NUMBER; };
    \\A::~A() {}
    \\template <class T> T twice(T x) { return x + x; }
    \\int run(A &a) { return twice(a.f()) + a.n; }
;

/// The other processors of C++.
const others = [_][]const u8{ "x86-linux-musl", "arm-linux-gnueabihf", "arm-linux-musleabi", "thumb-linux-musleabihf", "riscv64-linux-musl", "riscv32-linux-musl", "loongarch64-linux-musl", "loongarch32-linux-gnu", "aarch64_be-linux-gnu", "armeb-linux-gnueabihf", "thumbeb-linux-musleabi", "riscv64be-linux-musl", "riscv32be-linux-musl" } ++ linked;
const linked = [_][]const u8{ "mipsel-linux-musl", "mips64el-linux-musl", "powerpc64le-linux-musl", "mips-linux-musl", "mips64-linux-musl", "powerpc-linux-musl", "powerpc64-linux-musl", "s390x-linux-musl", "sparc64-linux-gnu", "sparc-linux-gnu" };

test "Objective-C and blocks as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\#include "head er.h"
        \\__attribute__((objc_root_class)) @interface Counter { Class isa; int n; }
        \\- (int)next;
        \\@end
        \\@implementation Counter
        \\- (int)next { n += TWO; return n; }
        \\@end
        \\int run(Counter *c) { return [c next]; }
        \\
    ;
    for ([_][]const u8{ "x86_64-macos", "aarch64-macos" }) |triple| for ([_]cfront.Language{ .objc, .objcpp }) |language| {
        const text = try testTextAs(arena.allocator(), language, source, triple, &.{ "-S", "-O2" });
        for ([_][]const u8{
            "_objc_msgSend",
            "_OBJC_CLASS_$_Counter",
            "__DATA,__objc_classlist,regular,no_dead_strip",
            "__DATA,__objc_imageinfo,regular,no_dead_strip",
            if (language == .objc) "\n_run:" else "\n__Z3runP7Counter:",
        }) |part| std.testing.expect(std.mem.find(u8, text, part) != null) catch |e| {
            std.debug.print("{s}, {t}: no '{s}'\n", .{ triple, language, part });
            return e;
        };
        // The assembler takes it.
        _ = try testTextAs(arena.allocator(), language, source, triple, &.{"-c"});
    };
    const counted = "@class Counter; void keep(Counter *); void hold(void); static __weak Counter *last; void run(Counter *c) { Counter *mine = c; last = mine; keep(mine); }";
    for ([_]cfront.Language{ .objc, .objcpp }) |language| {
        const text = try testTextAs(arena.allocator(), language, counted, "aarch64-macos", &.{ "-S", "-O2", "-fobjc-arc" });
        for ([_][]const u8{ "_objc_retain", "_objc_release", "_objc_storeWeak" }) |part| try std.testing.expect(std.mem.find(u8, text, part) != null);
    }
    const block = "int call(int (^f)(int)); int run(int n) { return call(^(int x) { return x + n; }); }";
    const text = try testTextAs(arena.allocator(), .c, block, "x86_64-macos", &.{ "-S", "-fblocks", "-std=gnu99" });
    try std.testing.expect(std.mem.find(u8, text, "__NSConcreteStackBlock") != null);
}

test "C++ as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-linux-gnu" } ++ others) |triple| {
        const text = try testText(arena.allocator(), test_source, triple, &.{ "-S", "-O2", "-DNUMBER=3" });
        const is_arm = starts(u8, triple, "arm") or starts(u8, triple, "thumb");
        const section = if (is_arm) "\t.section .text._ZN1A1fEv,\"axG\",%progbits,_ZN1A1fEv,comdat\n" else "\t.section .text._ZN1A1fEv,\"axG\",@progbits,_ZN1A1fEv,comdat\n";
        for ([_][]const u8{ "_ZTV1A:", "_ZTI1A:", "_ZTS1A:", "_Z3runR1A:", "_ZN1AD0Ev:", section }) |part| {
            if (std.mem.find(u8, text, part) == null) {
                std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "C++: small functions are copied to their callers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\int may(int);
        \\struct Guard { int *p; ~Guard() { *p = 0; } };
        \\template <class T> struct Box { T x; T get() const { return x; } void set(T y) { x = y; } };
        \\__attribute__((noinline)) static int apart(int x) { return x * 5; }
        \\// Nothing says that it does not throw.
        \\static int plain(int x) { return x + 3; }
        \\static int noisy(int x) { return may(x) + 1; }
        \\int run(int n) { int k = n; Guard g{&k}; Box<int> b{n}; b.set(plain(b.get())); return b.get() + apart(n) + noisy(n); }
    ;
    for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu", "riscv64-linux-musl" }) |triple| {
        const text = try testText(arena.allocator(), source, triple, &.{ "-S", "-O2" });
        try expectParts(text, &.{ "_Z3runi:", "_ZL5aparti:", "_ZL5noisyi:" });
        for ([_][]const u8{ "_ZNK3BoxIiE3getEv:", "_ZN3BoxIiE3setEi:", "_ZL5plaini:", "_ZN5GuardD2Ev:" }) |x| try std.testing.expect(std.mem.find(u8, text, x) == null);
        _ = try testText(arena.allocator(), source, triple, &.{"-O2"});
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
    for (others) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const bytes = try testText(arena.allocator(), test_source, triple, &.{ level, "-DNUMBER=3" });
        try std.testing.expect(starts(u8, bytes, "\x7fELF"));
    };
}

/// Numbers of 64 bits, variable arguments, memory of the stack, threads, methods by address,
/// objects that start once, `long double`, atomics.
const test_wide =
    \\#include <stdarg.h>
    \\struct V { long long n; V(long long x) : n(x) {} V(const V &o) : n(o.n) {} ~V(); virtual long long at(int k) const { return n / k; } int plain(int k) { return (int)n + k; } };
    \\V::~V() {}
    \\thread_local int here = 3;
    \\V &once() { static V v(5); return v; }
    \\long long sum(int count, ...) { va_list a; va_start(a, count); long long s = 0; double d = 0; while (count-- > 0) { s += va_arg(a, long long); d += va_arg(a, double); } va_end(a); return s + (long long)d; }
    \\int member(V &v, int (V::*f)(int), long long (V::*g)(int) const, int V::*) { return (v.*f)(1) + (int)(v.*g)(2); }
    \\int V::*nothing;
    \\V pass(V a, long double b) { return V(a.n % 7 + (long long)b); }
    \\int use(int n) { char *p = (char *)__builtin_alloca(n); p[0] = 1; V *list = new V[3]{1, 2, 3}; int r = member(list[1], &V::plain, &V::at, nullptr) + here++ + p[0]; delete[] list; return r + (int)sum(2, 5LL, 1.5, 6LL, 2.5) + (int)pass(once(), 2.0L).n; }
    \\int counter; int count() { return __atomic_add_fetch(&counter, 1, __ATOMIC_SEQ_CST); }
;

test "C++ with arm_neon.h and arm_fp16.h: every function, and programs" {
    const recipes_test = @import("recipes_test.sig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "aarch64-linux-gnu", "aarch64-macos", "aarch64-windows-gnu" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        for ([_][]const u8{ "arm_neon.h", "arm_fp16.h" }) |header| {
            const path = try std.fmt.allocPrint(arena.allocator(), "lib/include/{s}", .{header});
            const text = try Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena.allocator(), .unlimited);
            const made = try recipes_test.calls(arena.allocator(), header, text);
            _ = try testText(arena.allocator(), made.source, triple, &.{ "-isystem", "lib/include", level });
        }
        _ = try testText(arena.allocator(), recipes_test.program, triple, &.{ "-isystem", "lib/include", level });
    };
}

test "C++ with arm_sve.h: every function, and programs" {
    const recipes_test = @import("recipes_test.sig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try Io.Dir.cwd().readFileAlloc(std.testing.io, "lib/include/arm_sve.h", arena.allocator(), .unlimited);
    const made = try recipes_test.callsScalable(arena.allocator(), "arm_sve.h", text, 0, 1);
    _ = try testText(arena.allocator(), made.source, "aarch64-linux-gnu", &.{ "-isystem", "lib/include", "-O2" });
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        _ = try testText(arena.allocator(), recipes_test.program_sve, "aarch64-linux-gnu", &.{ "-isystem", "lib/include", level });
        // The names of others: "Calls to them are mangled as vendor extended types".
        const parts = try testText(arena.allocator(), "#include <arm_sve.h>\nsvint8_t f(svint8_t a, svbool_t p) { return svneg_x(p, a); }\n", "aarch64-linux-gnu", &.{ "-isystem", "lib/include", "-S", level });
        try expectParts(parts, &.{ "_Z1fu10__SVInt8_tu10__SVBool_t:", ".variant_pcs _Z1fu10__SVInt8_tu10__SVBool_t", "bl _Z1fu10__SVInt8_tu10__SVBool_t.sve" });
        const sized = "#include <arm_sve.h>\ntypedef svfloat32_t fixed __attribute__((arm_sve_vector_bits(512)));\nfixed f(fixed a) { return a + a; }\n";
        try expectParts(try testText(arena.allocator(), sized, "aarch64-linux-gnu", &.{ "-isystem", "lib/include", "-S", "-msve-vector-bits=512", level }), &.{"_Z1f9__SVE_VLSIu13__SVFloat32_tLj512EE:"});
    }
}

test "C++ with arm_neon.h on 32-bit ARM: every function, and programs" {
    const recipes_test = @import("recipes_test.sig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try Io.Dir.cwd().readFileAlloc(std.testing.io, "lib/include/arm_neon.h", arena.allocator(), .unlimited);
    const made = try recipes_test.calls32(arena.allocator(), text, true);
    const program = try std.mem.concat(arena.allocator(), u8, &.{ "#define _Static_assert static_assert\n#define _Alignof alignof\n", recipes_test.program32 });
    for ([_][]const u8{ "arm-linux-gnueabihf", "thumb-linux-musleabihf", "arm-linux-musleabi" }, 0..) |triple, k| for ([_][]const u8{ "-O0", "-O2" }, 0..) |level, n| {
        // In short: once for each instruction set and calling convention.
        if (recipes_test.every_combination or n == (k + 1) % 2) _ = try testText(arena.allocator(), made.source, triple, &.{ "-isystem", "lib/include", level });
        _ = try testText(arena.allocator(), program, triple, &.{ "-isystem", "lib/include", level });
        const parts = try testText(arena.allocator(), program, triple, &.{ "-isystem", "lib/include", "-S", level });
        try expectParts(parts, &.{"operators17__simd128_int32_t"});
    };
}

test "C++ with wasm_simd128.h: every function, and programs" {
    const recipes_test = @import("recipes_test.sig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try Io.Dir.cwd().readFileAlloc(std.testing.io, "lib/include/wasm_simd128.h", arena.allocator(), .unlimited);
    const made = try recipes_test.calls(arena.allocator(), "wasm_simd128.h", text);
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        for ([_][]const u8{ made.source, recipes_test.wasm_program }) |source| _ = try testText(arena.allocator(), source, "wasm32-wasi-musl", &.{ "-isystem", "lib/include", level });
        const parts = try testText(arena.allocator(), recipes_test.wasm_program, "wasm32-wasi-musl", &.{ "-isystem", "lib/include", "-S", level });
        try expectParts(parts, &.{ "f32x4.mul", "i8x16.shuffle 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7", "i8x16.bitmask", "(v128, i32, v128) -> (v128)", "v128.const 0, 0", "i32x4.mul" });
    }
}

test "C++: thread_local variables where a function finds them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\thread_local int first = 3;
        \\inline thread_local int second = 4;
        \\extern thread_local int third;
        \\int sum() { static thread_local int inside; return first++ + second++ + third + inside++; }
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), source, "aarch64-linux-gnu", &.{ level, "-S", "-femulated-tls" });
        for ([_][]const u8{ "__emutls_get_address", "__emutls_v.first:", "__emutls_t.second:" }) |x| try std.testing.expect(std.mem.find(u8, text, x) != null);
        try std.testing.expect(std.mem.find(u8, text, "__emutls_v.third:") == null);
        try std.testing.expect(std.mem.find(u8, text, "tls_object") == null);
        try std.testing.expect(std.mem.find(u8, text, "tpidr_el0") == null);
    }
}

test "C++ of 32 bits and more as objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-linux-gnu" } ++ others) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| for ([_][]const u8{ "-fno-PIC", "-fPIC" }) |pic| {
            const bytes = try testText(arena.allocator(), test_wide, triple, &.{ "-isystem", "lib/include", level, pic });
            try std.testing.expect(starts(u8, bytes, "\x7fELF"));
        };
    }
}

test "C++ for PowerPC with the GNU library: both kinds of long double" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "extern \"C\" long double sinl(long double);\nlong double f(long double x) { return __builtin_sinl(x) * x; }\nint g(long double x) { return __builtin_printf(\"%Lg\", x); }\n";
    for ([_][]const u8{ "powerpc64le-linux-gnu", "powerpc64-linux-gnu" }) |triple| {
        try expectParts(try testText(a, source, triple, &.{ "-S", "-O2" }), &.{ "_Z1fg:", "bl __gcc_qmul", "bl sinl", "bl printf" });
        try expectParts(try testText(a, source, triple, &.{ "-S", "-O2", "-mabi=ieeelongdouble" }), &.{ "_Z1fu9__ieee128:", "bl __mulkf3", "bl __sinieee128", "bl __printfieee128" });
        try expectParts(try testText(a, source, triple, &.{ "-S", "-O2", "-mlong-double-64" }), &.{ "_Z1fe:", "bl sinl", "bl printf" });
    }
    // The first ones cannot compute a square root.
    try expectParts(try testText(a, "double f(double x) { return __builtin_sqrt(x); }\nfloat g(float x) { return __builtin_sqrtf(x); }\n", "powerpc-linux-gnu", &.{ "-S", "-O2" }), &.{ "_Z1fd:", "bl sqrt\n", "bl sqrtf\n" });
}

const visual_targets = [_][]const u8{ "x86_64-windows-msvc", "aarch64-windows-msvc", "x86-windows-msvc" };

const test_visual =
    \\struct A { virtual ~A(); virtual int one(int); int a; };
    \\struct B : virtual A { virtual int two(); int one(int) override; int b; };
    \\struct C : B { C(int); ~C(); int two() override; int c; };
    \\A::~A() {} int A::one(int n) { return n + a; } int B::two() { return b; } int B::one(int n) { return n * b; }
    \\C::C(int n) : c(n) {} C::~C() {} int C::two() { return c; }
    \\int call(A *p) { return p->one(3); }
    \\int main_() { C *c = new C(4); A *a = c; int r = call(a) + (dynamic_cast<C *>(a) == c); delete a; return r; }
    \\int (A::*pointer)(int) = &A::one; int through(A *p) { return (p->*pointer)(1); }
    \\struct S { S(); ~S(); }; S early; S &late() { static S s; return s; }
    \\inline S shared; S *get() { return &shared; }
    \\extern "C" int plain(int); int use() { return plain(2); }
;

test "C++ of Visual C++ as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (visual_targets, 0..) |triple, i| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), test_visual, triple, &.{ "-S", "-fno-exceptions", level });
        for ([_][]const u8{
            "\"??_R0?AUA@@@8\":\n", "\"??_R0?AUC@@@8\":\n", "\"??_7A@@6B@\":\n", "\"??_8C@@7B@\":\n", "\t.section .rdata,\"dr\",largest,\"??_7",
            "\t.section \".CRT$XCU\",\"dr\"\n", "\t.section \".CRT$XCU\",\"dr\",associative,\"?shared@@3US@@A\"\n", "_Init_thread_header", "__RTDynamicCast", "??_7type_info@@6B@", "\"??_9A@@",
        }) |part| if (std.mem.find(u8, text, part) == null) {
            std.debug.print("{s}: no '{s}' in:\n{s}\n", .{ triple, part, text });
            return error.TestUnexpectedResult;
        };
        const own: []const []const u8 = if (i == 2) &.{ "\"?one@A@@UAEHH@Z\"", "\"??1A@@UAE@XZ\"", "\"??0C@@QAE@H@Z\"", "_plain", "\"??2@YAPAXI@Z\"" } else &.{ "\"?one@A@@UEAAHH@Z\"", "\"??1A@@UEAA@XZ\"", "\"??0C@@QEAA@H@Z\"", "@IMGREL", "\"??2@YAPEAX_K@Z\"" };
        for (own) |part| if (std.mem.find(u8, text, part) == null) {
            std.debug.print("{s}: no '{s}' in:\n{s}\n", .{ triple, part, text });
            return error.TestUnexpectedResult;
        };
        try std.testing.expect(std.mem.find(u8, text, "_ZT") == null and std.mem.find(u8, text, "__cxa_") == null);
    };
}

test "C++ of Visual C++ as objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (visual_targets, [_][]const u8{ "\x64\x86", "\x64\xaa", "\x4c\x01" }) |triple, start| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        for ([_][]const u8{ test_visual, test_source }) |source| {
            const bytes = try testText(arena.allocator(), source, triple, &.{ "-fno-exceptions", "-DNUMBER=3", level });
            try std.testing.expect(starts(u8, bytes, start));
            try std.testing.expect(std.mem.find(u8, bytes, ".?AUA@@\x00") != null);
        }
    };
}

test "versions of Visual C++" {
    try std.testing.expectEqual(@as(?u32, 1944), visualVersion("19.44.35207"));
    try std.testing.expectEqual(@as(?u32, 1944), visualVersion("1944"));
    try std.testing.expectEqual(@as(?u32, 1907), visualVersion("19.7"));
    try std.testing.expect(visualVersion("19") == null and visualVersion("x.1") == null);
}

test "C++ on M68k" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        for ([_][]const u8{ "-fexceptions", "-fno-exceptions" }) |how| {
            const small = try testText(arena.allocator(), test_source, "m68k-linux-musl", &.{ level, "-DNUMBER=3", how });
            try std.testing.expect(starts(u8, small, "\x7fELF\x01\x02"));
        }
        const caught = try testText(arena.allocator(), "void g(int); int f(int n) { struct D { int k; ~D() { g(k); } } d{n}; try { g(n); } catch (int e) { return e; } return 0; }\n", "m68k-linux-musl", &.{ level, "-S" });
        for ([_][]const u8{ "\t.cfi_personality 155, ", "\t.cfi_lsda 27, ", "\t.cfi_def_cfa 14, 8\n", ".gcc_except_table", "__cxa_begin_catch", "_Unwind_Resume" }) |x| try std.testing.expect(std.mem.find(u8, caught, x) != null);
        const long = try testText(arena.allocator(), "long double f(long double a, int b) { return a * b + 1; } bool g(long double a, long double b) { return a < b; } int h(long double a) { return (int)a; }\n", "m68k-linux-musl", &.{ level, "-S", "-fno-exceptions" });
        for ([_][]const u8{ "\tfmul.x (%a1), %fp0\n", "\tfsolt %d0\n", "\tfintrz.x (%a1), %fp0\n" }) |x| try std.testing.expect(std.mem.find(u8, long, x) != null);
        const wide = try testText(arena.allocator(), test_no_long, "m68k-linux-musl", &.{ level, "-isystem", "lib/include", "-fno-exceptions" });
        try std.testing.expect(starts(u8, wide, "\x7fELF\x01\x02"));
    }
}

/// As `test_wide`, for a processor without exceptions here.
const test_no_long =
    \\#include <stdarg.h>
    \\struct V { long long n; V(long long x) : n(x) {} V(const V &o) : n(o.n) {} ~V(); virtual long long at(int k) const { return n / k; } int plain(int k) { return (int)n + k; } };
    \\V::~V() {}
    \\thread_local int here = 3;
    \\long long sum(int count, ...) { va_list a; va_start(a, count); long long s = 0; double d = 0; while (count-- > 0) { s += va_arg(a, long long); d += va_arg(a, double); } va_end(a); return s + (long long)d; }
    \\int member(V &v, int (V::*f)(int), long long (V::*g)(int) const) { return (v.*f)(1) + (int)(v.*g)(2); }
    \\int use(int n) { char *p = (char *)__builtin_alloca(n); p[0] = 1; V v(n); int r = member(v, &V::plain, &V::at) + here++ + p[0]; return r + (int)sum(2, 5LL, 1.5, 6LL, 2.5); }
;

test "numbers and bit-fields of C++ in memory, the highest byte first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\extern const int number; const int number = 0x01020304;
        \\struct F { unsigned a : 4, b : 12, c : 16; }; extern const F fields; const F fields = {0xa, 0xbcd, 0x1234};
        \\extern const double real; const double real = 1.0;
        \\extern const wchar_t wide[2]; const wchar_t wide[2] = L"A";
    ;
    const Case = struct { []const u8, bool };
    for ([_]Case{ .{ "mips-linux-musl", true }, .{ "powerpc64-linux-musl", true }, .{ "s390x-linux-musl", true }, .{ "sparc64-linux-gnu", true }, .{ "sparc-linux-gnu", true }, .{ "riscv64be-linux-musl", true }, .{ "riscv64-linux-musl", false } }) |c| {
        const bytes = try testText(arena.allocator(), source, c[0], &.{"-O2"});
        const parts: [4][]const u8 = if (c[1])
            .{ "\x01\x02\x03\x04", "\xab\xcd\x12\x34", "\x3f\xf0\x00\x00\x00\x00\x00\x00", "\x00\x00\x00\x41\x00\x00\x00\x00" }
        else
            .{ "\x04\x03\x02\x01", "\xda\xbc\x34\x12", "\x00\x00\x00\x00\x00\x00\xf0\x3f", "\x41\x00\x00\x00\x00\x00\x00\x00" };
        for (parts) |part| try std.testing.expect(std.mem.find(u8, bytes, part) != null);
    }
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
    \\namespace shop { template <class T, int N> struct Box { T items[N]; int used : 3; static int made; __attribute__((noinline)) int add(T x) { items[0] = x; return ++made; } virtual ~Box() {} };
    \\template <class T, int N> int Box<T, N>::made;
    \\enum class Color : unsigned char { red, green = 7 }; Color last = Color::green; }
    \\struct Pair { double a; const char *b; Pair *next; };
    \\__attribute__((noinline)) static int sum(const Pair &p, Pair by_value) {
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
        // The variable of the loop is in a block of its own.
        if (eql(u8, level, "-O0")) try std.testing.expect(std.mem.find(u8, text, "block") != null);
        const five = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-gdwarf-5", level });
        try expectParts(five, &.{ "debug_rnglists", "\t.asciz \"total\"\n" });
        // Only lines and functions.
        const less = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-g1", level });
        try std.testing.expect(std.mem.find(u8, less, "\t.loc 1 6 0\n") != null);
        try std.testing.expect(std.mem.find(u8, less, "\"by_value\"") == null);
        const nothing = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-g0", level });
        try std.testing.expect(std.mem.find(u8, nothing, "\t.loc") == null and std.mem.find(u8, nothing, "debug_") == null);
    };
}

test "C++ for debuggers: variables in registers, and the same code without" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "x86_64-linux-gnu", "aarch64-linux-gnu" }) |triple| {
        for ([_][]const u8{ test_debug, test_exceptions }) |source| {
            const plain = try cfront.codeOf(a, try testText(a, source, triple, &.{ "-c", "-O2" }));
            const object = try testText(a, source, triple, &.{ "-c", "-O2", "-g" });
            try std.testing.expectEqualSlices(u8, plain, try cfront.codeOf(a, object));
            try std.testing.expect(std.mem.find(u8, object, ".debug_loc\x00") != null);
        }
    }
    const text = try testText(a, test_debug, "x86_64-windows-gnu", &.{ "-S", "-O2", "-g", "-gcodeview" });
    try std.testing.expect(std.mem.find(u8, text, "\t.cv_def_range .Lvar") != null);
}
test "C++ for debuggers: coroutines" {
    const source =
        \\namespace std {
        \\template <class R, class...> struct coroutine_traits { using promise_type = typename R::promise_type; };
        \\template <class P = void> struct coroutine_handle;
        \\template <> struct coroutine_handle<void> { void *at = nullptr; static coroutine_handle from_address(void *a) noexcept { coroutine_handle h; h.at = a; return h; } };
        \\template <class P> struct coroutine_handle { void *at = nullptr; static coroutine_handle from_address(void *a) noexcept { coroutine_handle h; h.at = a; return h; } operator coroutine_handle<>() const noexcept { return coroutine_handle<>::from_address(at); } };
        \\struct suspend_always { bool await_ready() const noexcept { return false; } void await_suspend(coroutine_handle<>) const noexcept {} void await_resume() const noexcept {} };
        \\}
        \\struct task { struct promise_type { task get_return_object() { return {}; } std::suspend_always initial_suspend() { return {}; } std::suspend_always final_suspend() noexcept { return {}; } std::suspend_always yield_value(int) { return {}; } void return_void() {} void unhandled_exception() {} }; };
        \\extern "C" void note(int *);
        \\task steps(int limit) { for (int counter = 0; counter < limit; ++counter) { note(&counter); co_yield counter; } }
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu", "wasm32-wasi" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(a, source, triple, &.{ "-S", "-g", level, "-std=c++20" });
        try expectParts(text, &.{ "\"counter\"", "\"limit\"", "\"steps\"" });
        // The address of the frame, and further from there.
        if (level[2] == '0') try expectParts(text, &.{"\t.byte 6\n\t.byte 35\n"});
    };
    const plain = try cfront.codeOf(a, try testText(a, source, "x86_64-linux-gnu", &.{ "-c", "-O2", "-std=c++20" }));
    try std.testing.expectEqualSlices(u8, plain, try cfront.codeOf(a, try testText(a, source, "x86_64-linux-gnu", &.{ "-c", "-O2", "-std=c++20", "-g" })));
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

test "C++ for debuggers: CodeView" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-windows-gnu", "aarch64-windows-gnu" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), test_debug, triple, &.{ "-S", "-g", "-gcodeview", level });
        try expectParts(text, &.{ "\t.cv_file 1 \"", "\t.cv_func_id 0\n", "\t.cv_loc ", " 1 6 0\n", "\t.cv_linetable 0, ", "\t.section .debug$S,\"drD\",associative,_ZN4shop3BoxIcLi4EE3addEc\n", "\t.cv_filechecksums\n", "\t.section .debug$T,\"drD\"\n" });
        // The size of the frame.
        try std.testing.expect(std.mem.find(u8, text, ",0,18,16,") != null);
        try std.testing.expect(std.mem.find(u8, text, "\t.loc ") == null and std.mem.find(u8, text, "debug_info") == null);
        for ([_][]const u8{ test_debug, test_exceptions }) |source| {
            const object = try testText(arena.allocator(), source, triple, &.{ "-g", "-gcodeview", level });
            try std.testing.expect(std.mem.find(u8, object, ".debug$S") != null and std.mem.find(u8, object, ".debug$T") != null);
            // As Microsoft writes it, without a space.
            if (source.ptr == test_debug.ptr) try expectParts(object, &.{ "shop::Box<char,4>\x00", "by_value\x00", "total\x00", "green\x00" });
        }
    };
}

const dwarf = [_][]const u8{ "\t.cfi_personality 155, .LW", "\t.cfi_lsda 27, .Lexception", "\t.section .gcc_except_table,\"a\",@progbits\n", "\t.long .LW" };
const ehabi = [_][]const u8{ "\t.fnstart\n", "\t.setfp r", "\t.save {", "\t.personality __gxx_personality_v0\n\t.handlerdata\n", "\t.long _ZTI1E(TARGET2)\n", "\t.fnend\n", "__cxa_end_cleanup" };

test "exceptions as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Want = struct { []const u8, []const []const u8 };
    for ([_]Want{
        .{ "x86_64-linux-gnu", &.{ "\t.cfi_personality 155, .LW", "\t.cfi_lsda 27, .Lexception", "\t.section .gcc_except_table,\"a\",@progbits\n", "\t.section .gcc_except_table._Z4oncei,\"aG\",@progbits,_Z4oncei,comdat\n", "\t.long .LW" } },
        .{ "aarch64-macos", &.{ "\t.cfi_personality 155, ___gxx_personality_v0\n", "\t.cfi_lsda 16, Lexception", "\t.section __TEXT,__gcc_except_tab\n", "\t.long __ZTI1E@GOT-Lexception" } },
        .{ "x86_64-windows-gnu", &.{ "\t.seh_handler __gxx_personality_seh0, @unwind, @except\n", "\t.seh_handlerdata\n", "\t.quad _ZTI1E\n" } },
        .{ "x86-linux-gnu", &dwarf },
        .{ "riscv64-linux-gnu", &dwarf },
        .{ "riscv32-linux-gnu", &dwarf },
        .{ "loongarch32-linux-gnu", &dwarf },
        .{ "loongarch64-linux-gnu", &dwarf },
        .{ "mipsel-linux-musl", &dwarf },
        .{ "mips64el-linux-musl", &dwarf },
        .{ "powerpc64le-linux-musl", &dwarf },
        .{ "powerpc-linux-musl", &dwarf },
        .{ "s390x-linux-musl", &dwarf },
        .{ "sparc64-linux-gnu", &dwarf },
        .{ "sparc-linux-gnu", &dwarf },
        .{ "arm-linux-gnueabihf", &ehabi },
        .{ "thumb-linux-gnueabihf", &ehabi },
    }) |x| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), test_exceptions, x[0], &.{ "-S", level });
        for (x[1]) |part| if (std.mem.find(u8, text, part) == null) {
            std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        };
    };
}

test "exceptions of Visual C++" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const more =
        \\struct A { virtual ~A(); int a; }; struct B { B(const B &); B(); ~B(); int b; }; struct C : A, virtual B { C(); };
        \\void may(); int both(const char *s) { try { may(); throw C(); } catch (const B &b) { return b.b; } catch (const char *p) { return *p; } catch (C c) { throw; } }
        \\void text(const char *s) { try { throw s; } catch (...) {} }
        \\void never() noexcept { A a; may(); }
    ;
    for ([_][]const u8{ "x86_64-windows-msvc", "aarch64-windows-msvc" }) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| {
        try expectParts(try testText(arena.allocator(), test_exceptions, triple, &.{ "-S", level }), &.{
            "\t.seh_handler __sig_eh_personality, @unwind, @except\n", "\t.seh_handlerdata\n", "_CxxThrowException", "__sig_eh_begin", "__sig_eh_resume", "__std_terminate",
            "\"??_R0?AUE@@@8\"@IMGREL", "\"??_R0H@8\"",
        });
        try expectParts(try testText(arena.allocator(), more, triple, &.{ "-S", level }), &.{ "\"??_R0PEAD@8\"", "\"??_R0PEAX@8\"@IMGREL", "\"??0B@@QEAA@AEBU0@@Z\"@IMGREL", "__sig_eh_rethrow" });
        for ([_][]const u8{ test_exceptions, more }) |source| _ = try testText(arena.allocator(), source, triple, &.{level});
    };
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        try expectParts(try testText(arena.allocator(), test_exceptions, "x86-windows-msvc", &.{ "-S", level }), &.{
            "\tpushl $___sig_eh_personality\n\tpushl %fs:0\n\tmovl %esp, %fs:0\n", "\tpushl -36(%esi)\n\tpopl %fs:0\n\tmovl %esi, %esp\n", "___sig_eh_throw", "___sig_eh_begin",
            // In what describes a thrown object.
            "\t.long \"??_R0?AUE@@@8\"\n",
        });
        // An object that is not to be moved is made among the arguments.
        const by_value =
            \\struct O { O(int); O(const O &); ~O(); O *me; }; struct V { virtual int f(O a, int b); }; struct W { virtual ~W(); int w; }; struct X : W, V { int f(O a, int b) override; };
            \\int f(O a, int b, O c); int __stdcall g(O a); int X::f(O a, int b) { return a.me == &a ? b : 0; }
            \\int h(V &v, int (*p)(O, ...)) { auto l = [](O a) { return a.me == &a ? 1 : 0; }; int (*q)(O) = l; return f(1, 2, 3) + g(O(4)) + v.f(5, 6) + p(7, 8) + q(9); }
            \\int k(int n) { int s = 0; while (n--) try { s += f(n, n, n); } catch (int e) { s += e; } catch (O o) { s--; } return s; }
        ;
        try expectParts(try testText(arena.allocator(), by_value, "x86-windows-msvc", &.{ "-S", level }), &.{"\tmovl %esp, %edi\n\tmovl %eax, %esp\n\tcalll *%ebx\n\tmovl %edi, %esp\n"});
        _ = try testText(arena.allocator(), by_value, "x86-windows-msvc", &.{level});
        for ([_][]const u8{ test_exceptions, more }) |source| _ = try testText(arena.allocator(), source, "x86-windows-msvc", &.{level});
    }
}

test "inline assembly of Visual C++" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\int g; static int f(int a) { return a; }
        \\extern "C" long long shift(long long v, int n) { __asm { mov ecx, n
        \\  mov eax, dword ptr [v] ; a comment, isn't it
        \\  mov edx, dword ptr [v+4]
        \\  shld edx, eax, cl
        \\  shl eax, cl } }
        \\extern "C" int loop(int n) { int a = 1, b = 2, c = 3, d = 4; __asm {
        \\again: dec n
        \\  jg again
        \\  jz out
        \\  push a
        \\  call f
        \\  add esp, 4
        \\  mov g, 0FFh
        \\  lea esi, d
        \\  xor b, 7
        \\  mov c, eax } return a + b + c + d; out: return 0; }
        \\extern "C" __declspec(naked) int bare(int) { __asm mov eax, [esp + 4]
        \\  __asm ret }
        \\void stop() { __asm int 3; }
        \\static_assert(1ui64 << 63 == 0x8000000000000000ui64 && sizeof 1i8 == 1 && 0x1ffui8 == 255 && sizeof(int *__ptr64) == 8);
        \\#if 1ui64 != 1i32
        \\#error
        \\#endif
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        try expectParts(try testText(arena.allocator(), source, "x86-windows-msvc", &.{ "-S", level }), &.{
            "\tshld edx, eax, cl\n", "[+4]\n", "\tjg .Lasm", "\tcall \"?f@@YAHH@Z\"\n", "dword ptr [\"?g@@3HA\"], 0x0FF\n", "\tmovl %esp, %ebp\n", "\tpopl 0(%ecx)\n", "\tint 3\n",
        });
        _ = try testText(arena.allocator(), source, "x86-windows-msvc", &.{level});
    }
}

test "exceptions as objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "x86_64-linux-musl", "aarch64-linux-gnu", "aarch64-macos", "x86_64-macos", "x86_64-windows-gnu", "aarch64-windows-gnu" }) |triple| {
        for ([_][]const u8{ "-O0", "-O2" }) |level| _ = try testText(arena.allocator(), test_exceptions, triple, &.{level});
    }
    for (others) |triple| for ([_][]const u8{ "-O0", "-O2" }) |level| for ([_][]const u8{ "-fno-PIC", "-fPIC" }) |pic| {
        _ = try testText(arena.allocator(), test_exceptions, triple, &.{ level, pic });
        _ = try testText(arena.allocator(), test_debug, triple, &.{ level, pic, "-g" });
    };
}

/// All parts of a text.
fn expectParts(text: []const u8, parts: []const []const u8) !void {
    for (parts) |part| if (std.mem.find(u8, text, part) == null) {
        std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}

test "C++ for WebAssembly" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const more =
        \\struct Nothing {};
        \\struct One { float x; };
        \\struct M { int a, b; ~M(); };
        \\extern "C" int out(int, const char *, ...);
        \\int first(Nothing, One o, long long n, M m) { return (int)o.x + (int)n + m.a; }
        \\M made(int n) { return M{n, n}; }
        \\typedef int (*op)(int, One);
        \\int through(op f) { return f(1, One{2}) + out(1, "%d", 3); }
        \\static M late{1, 2};
        \\__attribute__((export_name("go"))) int go() { return made(3).a; }
        \\__attribute__((import_module("env"), import_name("tick"))) void tick();
        \\int main() { tick(); return go(); }
    ;
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        for ([_][]const u8{ "wasm32-wasi-musl", "wasm32-freestanding" }) |triple| {
            for ([_][]const u8{ test_wide, more }) |source| {
                const bytes = try testText(arena.allocator(), source, triple, &.{ "-isystem", "lib/include", level });
                try std.testing.expect(starts(u8, bytes, "\x00asm\x01\x00\x00\x00"));
            }
        }
        const text = try testText(arena.allocator(), test_source, "wasm32-wasi-musl", &.{ "-S", level, "-DNUMBER=3" });
        try expectParts(text, &.{
            "\t.functype _Z3runR1A (i32) -> (i32)\n",
            // The object's address comes back.
            "\t.functype _ZN1AD2Ev (i32) -> (i32)\n",
            "\t.functype _ZN1AD0Ev (i32) -> ()\n",
            "\t.functype _ZdlPv (i32) -> ()\n",
            "_ZTV1A:",
        });
        try expectParts(try testText(arena.allocator(), more, "wasm32-wasi-musl", &.{ "-S", level }), &.{
            "\t.functype _Z5first7Nothing3Onex1M (f32, i64, i32) -> (i32)\n",
            "\t.functype _Z4madei (i32, i32) -> ()\n",
            "\t.functype out (i32, i32, i32) -> (i32)\n",
            "\tcall_indirect ",
            "\t.export_name _Z2gov, \"go\"\n",
            "\t.import_name _Z4tickv, \"tick\"\n",
            "\t.set __main_void, main\n",
            "\tcall __cxa_atexit\n",
        });
    }
}

test "exceptions of WebAssembly" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const triple = "wasm32-wasi-musl";
    for ([_][]const u8{ "-O0", "-O2" }) |level| {
        const text = try testText(arena.allocator(), test_exceptions, triple, &.{ "-S", level, "-fwasm-exceptions" });
        try expectParts(text, &.{
            "\ttry\n",
            "\tcatch __cpp_exception\n",
            "\tthrow __cpp_exception\n",
            "\t.tagtype __cpp_exception i32\n",
            "GCC_except_table",
            "\tcall _Unwind_CallPersonality\n",
            "__wasm_lpad_context",
            "\t.functype __cxa_throw (i32, i32, i32) -> ()\n",
        });
        const bytes = try testText(arena.allocator(), test_exceptions, triple, &.{ level, "-fwasm-exceptions" });
        try std.testing.expect(starts(u8, bytes, "\x00asm\x01\x00\x00\x00"));
        // Without the option no handler is ever entered.
        const plain = try testText(arena.allocator(), test_exceptions, triple, &.{ "-S", level });
        try std.testing.expect(std.mem.find(u8, plain, "\tcatch") == null and std.mem.find(u8, plain, "GCC_except_table") == null);
    }
}
