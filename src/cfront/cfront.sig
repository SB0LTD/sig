//! C without Clang: Aro reads the file, Lower.sig makes functions of the optimizer from it,
//! zpm's assembler makes the object. One call compiles one file, in this process: there is no
//! global state, and nothing in here ends the program.
//!
//! The command line is Clang's, as Compilation.sig writes it for C files. What this compiler
//! cannot do is refused; what changes nothing in the code (warnings of Clang, tuning) is dropped.
//!
//! Tests: `sig test` with this file as root and the modules `aro`, `sig_opt` and `sig_asm`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aro = @import("aro");
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const Module = @import("Module.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;

pub const Language = enum { c, assembly, assembly_with_cpp };

pub const Message = struct {
    kind: enum { note, warning, @"error" },
    path: []const u8 = "",
    /// From 1; 0: none.
    line: u32 = 0,
    column: u32 = 0,
    text: []const u8,
};

pub const Job = struct {
    gpa: Allocator,
    /// Outlives the messages.
    arena: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    target: *const std.Target,
    /// `<lib>/compiler/aro/include`, and `<lib>/include` for the headers of processors.
    lib_dir: []const u8,
    language: Language,
    /// The source and Clang's options, without the program's name.
    args: []const []const u8,
    messages: std.ArrayList(Message) = .empty,

    pub fn fail(job: *Job, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, Failed } {
        try job.messages.append(job.arena, .{ .kind = .@"error", .text = try std.fmt.allocPrint(job.arena, fmt, args) });
        return error.Failed;
    }
};

pub const Error = error{ OutOfMemory, Failed };

/// Whether code for this target can be made at all.
pub fn supports(target: *const std.Target) bool {
    switch (target.cpu.arch) {
        .x86_64, .aarch64 => {},
        else => return false,
    }
    switch (target.ofmt) {
        .elf, .coff, .macho => {},
        else => return false,
    }
    // Pointers of 4 bytes and floats in general registers are conventions of their own.
    if (target.ptrBitWidth() != 64 or target.abi.float() == .soft) return false;
    return true;
}

const Emit = enum { object, assembly, preprocessed };

const Flags = struct {
    /// For Aro.
    aro: std.ArrayList([]const u8) = .empty,
    source: ?[]const u8 = null,
    output: ?[]const u8 = null,
    emit: Emit = .object,
    dep_target: ?[]const u8 = null,
    cpu: std.Target.Cpu,
    freestanding: bool = false,
    version: bool = false,
    o: Module.Options = .{},
};

pub fn compile(job: *Job) Error!void {
    var x: Flags = .{ .cpu = job.target.cpu };
    try flags(job, &x);
    if (x.version) return writeOut(job, null, "Sig C compiler (Aro " ++ aro.version_str ++ ")\n");
    if (!supports(job.target)) return job.fail("C for this target needs Clang", .{});
    const source = x.source orelse return job.fail("no input file", .{});
    if (job.language == .assembly) {
        const text = Io.Dir.cwd().readFileAlloc(job.io, source, job.gpa, .unlimited) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return job.fail("cannot read '{s}': {t}", .{ source, e }),
        };
        defer job.gpa.free(text);
        if (x.emit != .object) return writeOut(job, x.output, text);
        return assembleTo(job, &x, text, source);
    }
    return front(job, &x);
}

// The command line.

/// Options with another argument that say nothing about the code.
const two_words = [_][]const u8{ "--param", "-Xpreprocessor", "-Xassembler", "-Xlinker", "-mllvm", "--serialize-diagnostics", "-arch", "-z", "-T", "-u" };
/// Things that would be missing in the program if they were dropped.
const refused = [_][]const u8{
    "-fopenmp",          "-fpatchable-function-entry=", "-fsanitize-coverage", "-finstrument-functions",
    "-fsplit-stack",     "-include-pch",                "-emit-pch",           "-emit-llvm",
    "-fcf-protection=b", "-fcf-protection=f",           "-mbranch-protection=b", "-mbranch-protection=s",
    "-msoft-float",      "-mgeneral-regs-only",         "-fshort-wchar",       "-mlong-double-",
    "-fpack-struct",     "-mcmodel=large",              "-mcmodel=medium",     "-fdirect-access-external-data",
};
/// Options of Aro, by how they start.
const for_aro = [_][]const u8{
    "-D",            "-U",        "-I",       "-std=",       "-W",            "-fvisibility=", "-fmacro-prefix-map=",
    "-fgnuc-version", "-fcommon", "-fno-common", "-fshort-enums", "-fno-short-enums", "-fsigned-char", "-fno-signed-char",
    "-funsigned-char", "-fno-unsigned-char", "-fms-extensions", "-fno-ms-extensions", "-fdeclspec", "-fno-declspec",
    "-fblocks",      "-fno-blocks", "-fdollars-in-identifiers", "-fno-dollars-in-identifiers", "-fdigraphs", "-fno-digraphs",
    "-fchar8_t",     "-fno-char8_t", "-ffp-eval-method=", "-pedantic", "-dM", "-dD", "-dN", "-undef", "-pthread",
    "-fPIC",         "-fpic",     "-fno-PIC", "-fno-pic",    "-fPIE",         "-fpie",         "-fno-PIE", "-fno-pie",
};
const for_aro_exact = [_][]const u8{ "-w", "-P", "-C", "-CC", "-MD", "-M", "-MV", "-g", "-g0", "-gcodeview", "-gdwarf", "-gdwarf-2", "-gdwarf-3", "-gdwarf-4", "-gdwarf-5", "-gdwarf32", "-gdwarf64", "-nostdinc" };
/// With a path in the same or in the next argument.
const with_path = [_][]const u8{ "-isystem", "-iquote", "-idirafter", "-iframework", "-isysroot", "-include", "-imacros", "-F", "-MF" };

fn any(arg: []const u8, list: []const []const u8) bool {
    for (list) |s| if (eql(u8, arg, s)) return true;
    return false;
}
fn anyStart(arg: []const u8, list: []const []const u8) bool {
    for (list) |s| if (starts(u8, arg, s)) return true;
    return false;
}

fn flags(job: *Job, x: *Flags) Error!void {
    const arena = job.arena;
    const args = job.args;
    const own_headers = try std.fs.path.join(arena, &.{ job.lib_dir, "include" });
    const aro_headers = try std.fs.path.join(arena, &.{ job.lib_dir, "compiler", "aro", "include" });
    try x.aro.append(arena, "sig");
    // Options are not known by the same names everywhere.
    try x.aro.append(arena, "-Wno-unknown-warning-option");
    var headers = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') {
            if (x.source != null) return job.fail("more than one input file: '{s}'", .{arg});
            x.source = arg;
            continue;
        }
        if (anyStart(arg, &refused)) return job.fail("'{s}' is not supported without Clang", .{arg});
        if (eql(u8, arg, "-Xclang") or eql(u8, arg, "-Xclangas")) {
            i += 1;
            if (i == args.len) break;
            if (anyStart(args[i], &refused)) return job.fail("'{s}' is not supported without Clang", .{args[i]});
            // The processor comes with the target.
            continue;
        }
        if (eql(u8, arg, "-target") or eql(u8, arg, "-x") or any(arg, &two_words)) {
            i += 1;
            continue;
        }
        if (eql(u8, arg, "--version")) {
            x.version = true;
        } else if (eql(u8, arg, "-c")) {
            x.emit = .object;
        } else if (eql(u8, arg, "-S")) {
            x.emit = .assembly;
        } else if (eql(u8, arg, "-E")) {
            x.emit = .preprocessed;
        } else if (eql(u8, arg, "-MMD")) {
            try x.aro.append(arena, "-MD");
        } else if (eql(u8, arg, "-MM")) {
            try x.aro.append(arena, "-M");
            x.emit = .preprocessed;
        } else if (eql(u8, arg, "-MT") or eql(u8, arg, "-MQ")) {
            i += 1;
            if (i < args.len) x.dep_target = args[i];
        } else if (starts(u8, arg, "-o")) {
            if (arg.len > 2) {
                x.output = arg[2..];
            } else {
                i += 1;
                if (i == args.len) return job.fail("expected a path behind -o", .{});
                x.output = args[i];
            }
        } else if (any(arg, &with_path)) {
            i += 1;
            if (i == args.len) return job.fail("expected a path behind {s}", .{arg});
            if (eql(u8, arg, "-isystem") and eql(u8, args[i], own_headers)) {
                // Aro has some of these headers itself; the others follow behind those of the C library.
                headers = true;
                try x.aro.appendSlice(arena, &.{ "-isystem", aro_headers });
            } else try x.aro.appendSlice(arena, &.{ arg, args[i] });
        } else if (anyStart(arg, &with_path)) {
            try x.aro.append(arena, arg);
        } else if (starts(u8, arg, "-O")) {
            const level = arg[2..];
            x.o.optimize = !eql(u8, level, "0");
            x.o.small = eql(u8, level, "s") or eql(u8, level, "z");
            try x.aro.append(arena, if (level.len == 0) "-O1" else if (level[0] >= '4' and level[0] <= '9') "-O3" else arg);
        } else if (eql(u8, arg, "-ffreestanding")) {
            x.freestanding = true;
            x.o.builtins = false;
        } else if (eql(u8, arg, "-fhosted")) {
            x.freestanding = false;
        } else if (eql(u8, arg, "-Wall") or eql(u8, arg, "-Wextra")) {
            // Clang's sets of warnings; Aro shows its own.
        } else if (any(arg, &for_aro_exact) or anyStart(arg, &for_aro)) {
            // -Wa, -Wp and -Wl are for other programs.
            if (starts(u8, arg, "-Wa,") or starts(u8, arg, "-Wp,") or starts(u8, arg, "-Wl,")) continue;
            // A name behind it may be an argument of its own.
            const alone = eql(u8, arg, "-D") or eql(u8, arg, "-U") or eql(u8, arg, "-I");
            try x.aro.append(arena, arg);
            if (alone) {
                i += 1;
                if (i == args.len) return job.fail("expected a name behind {s}", .{arg});
                try x.aro.append(arena, args[i]);
            }
            if (eql(u8, arg, "-M")) x.emit = .preprocessed;
        } else if (starts(u8, arg, "-f")) {
            try codeFlag(job, x, arg);
        } else if (starts(u8, arg, "-m")) {
            machineFlag(job, x, arg);
        }
        // The rest is about messages, or about linking.
    }
    if (!headers and job.language == .c and !any("-nostdinc", args)) try x.aro.appendSlice(arena, &.{ "-isystem", aro_headers });
    if (headers or !any("-nostdinc", args)) try x.aro.appendSlice(arena, &.{ "-idirafter", own_headers });
    if (!any("-nostdinc", args)) try x.aro.append(arena, "-nostdinc");
    // Without it Aro refuses -C.
    if (x.emit == .preprocessed) try x.aro.append(arena, "-E");
    if (job.language == .assembly_with_cpp) try x.aro.append(arena, "-D__ASSEMBLER__=1");
    const triple = job.target.zigTriple(arena) catch return error.OutOfMemory;
    try x.aro.appendSlice(arena, &.{ "-target", triple });
    if (x.source) |s| try x.aro.append(arena, s);
    if (x.output) |s| try x.aro.appendSlice(arena, &.{ "-o", s });
}

fn codeFlag(job: *Job, x: *Flags, arg: []const u8) Error!void {
    const name = arg[2..];
    const off = starts(u8, name, "no-");
    const base = if (off) name[3..] else name;
    const on = !off;
    const o = &x.o;
    if (eql(u8, base, "function-sections")) {
        o.function_sections = on;
    } else if (eql(u8, base, "data-sections")) {
        o.data_sections = on;
    } else if (eql(u8, base, "omit-frame-pointer")) {
        o.omit_frame_pointer = on;
    } else if (eql(u8, base, "unwind-tables") or eql(u8, base, "asynchronous-unwind-tables") or eql(u8, base, "exceptions")) {
        // One of them is enough, and `-fno-asynchronous-unwind-tables -funwind-tables` keeps them.
        if (on or !eql(u8, base, "exceptions")) o.unwind_tables = on;
    } else if (eql(u8, base, "wrapv") or eql(u8, base, "strict-overflow")) {
        o.wrapv = on == eql(u8, base, "wrapv");
    } else if (eql(u8, base, "builtin")) {
        o.builtins = on and !x.freestanding;
    } else if (off and starts(u8, base, "builtin-")) {
        o.builtins = false;
    } else if (eql(u8, base, "gnu89-inline")) {
        o.gnu_inline = on;
    } else if (cut(u8, base, "tls-model=")) |model| {
        o.tls_model = std.meta.stringToEnum(aro.Attribute.Args.TlsModel, model) orelse return job.fail("unknown model in '{s}'", .{arg});
    } else if (cut(u8, base, "sanitize=")) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |s| {
            if (eql(u8, s, "undefined")) {
                o.trap_undefined = on;
            } else if (off and any(s, &.{ "all", "shift", "signed-integer-overflow", "integer-divide-by-zero", "unreachable", "vla-bound" })) {
                // There is one switch for all of them.
                o.trap_undefined = false;
            } else if (on and any(s, &.{ "address", "thread", "memory", "fuzzer", "fuzzer-no-link", "leak", "cfi", "kcfi", "shadow-call-stack", "safe-stack" })) {
                return job.fail("'-fsanitize={s}' is not supported without Clang", .{s});
            }
        }
    }
}

/// `-mavx2` and the like for one file; the others are part of the target already.
fn machineFlag(job: *Job, x: *Flags, arg: []const u8) void {
    if (eql(u8, arg, "-mstrict-align")) x.o.strict_align = true;
    const off = starts(u8, arg, "-mno-");
    const name = if (off) arg[5..] else arg[2..];
    for (job.target.cpu.arch.allFeaturesList(), 0..) |feature, i| {
        if (!eql(u8, feature.llvm_name orelse continue, name)) continue;
        if (off) x.cpu.features.removeFeature(@intCast(i)) else x.cpu.features.addFeature(@intCast(i));
        break;
    }
    if (!off) x.cpu.features.populateDependencies(job.target.cpu.arch.allFeaturesList());
}

// Aro.

fn front(job: *Job, x: *Flags) Error!void {
    const gpa = job.gpa;
    var diagnostics: aro.Diagnostics = .{ .output = .{ .to_list = .{ .arena = .init(gpa) } } };
    defer diagnostics.deinit();
    var comp = aro.Compilation.init(.{
        .gpa = gpa,
        .arena = job.arena,
        .io = job.io,
        .diagnostics = &diagnostics,
        .environ_map = job.environ_map,
    }) catch return error.OutOfMemory;
    defer comp.deinit();
    var driver: aro.Driver = .{ .comp = &comp, .diagnostics = &diagnostics, .aro_name = "sig" };
    defer driver.deinit();
    var tc: aro.Toolchain = .{ .driver = &driver };
    defer tc.deinit();
    const failed = if (read(job, x, &driver, &tc)) |_| false else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed, error.FatalError => true,
        else => |k| {
            try collect(job, &diagnostics);
            return job.fail("reading the source failed: {t}", .{k});
        },
    };
    // Those of the code generator are there already; the order does not matter: they are never mixed.
    try collect(job, &diagnostics);
    if (failed or diagnostics.errors != 0) {
        for (job.messages.items) |m| if (m.kind == .@"error") return error.Failed;
        return job.fail("compilation failed", .{});
    }
}

fn collect(job: *Job, d: *const aro.Diagnostics) Error!void {
    for (d.output.to_list.messages.items) |m| {
        var to: Message = .{
            .kind = switch (m.effective_kind) {
                .off => continue,
                .note => .note,
                .warning => .warning,
                .@"error", .@"fatal error" => .@"error",
            },
            .text = try job.arena.dupe(u8, m.text),
        };
        if (m.location) |at| {
            to.path = try job.arena.dupe(u8, at.path);
            to.line = at.line_no;
            to.column = at.col;
        }
        try job.messages.append(job.arena, to);
    }
}

fn read(job: *Job, x: *Flags, d: *aro.Driver, tc: *aro.Toolchain) !void {
    const gpa = job.gpa;
    const comp = d.comp;
    comp.langopts.asm_source = job.language == .assembly_with_cpp;
    const macros = macros: {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        if (x.freestanding) {
            // Aro would forget the operating system, which decides about the sizes of types.
            try buf.appendSlice(gpa, "#undef __STDC_HOSTED__\n#define __STDC_HOSTED__ 0\n");
        }
        var none: [64]u8 = undefined;
        var nowhere: Io.Writer.Discarding = .init(&none);
        if (try d.parseArgs(&nowhere.writer, &buf, x.aro.items)) return error.Failed;
        const text = try buf.toOwnedSliceSentinel(gpa, 0);
        errdefer gpa.free(text);
        break :macros try comp.addSourceFromOwnedBuffer("<command line>", text, .user);
    };
    if (d.inputs.items.len != 1) return job.fail("expected one input file", .{});
    const source = d.inputs.items[0];
    // Exactly the target of this compilation, whatever its name says.
    comp.target.cpu = x.cpu;
    comp.target.os = job.target.os;
    comp.target.abi = job.target.abi;
    comp.target.ofmt = job.target.ofmt;

    try tc.discover();
    try tc.defineSystemIncludes();
    try comp.initSearchPath(d.includes.items, false);
    const builtin = try comp.generateBuiltinMacros(d.system_defines);

    var pp = try aro.Preprocessor.init(comp, .{ .base_file = source.id, .path_replacements = d.macro_prefix_map.items });
    defer pp.deinit();
    var name_buf: [std.fs.max_name_bytes]u8 = undefined;
    var dep = try d.initDepFile(source, &name_buf);
    defer if (dep) |*f| f.deinit(gpa);
    if (dep) |*f| {
        pp.dep_file = f;
        if (x.dep_target) |t| f.target = t;
    }
    if (comp.langopts.ms_extensions) comp.ms_cwd_source_id = source.id;
    const is_c = job.language == .c;
    const dump = d.debug_dump_letters.getPreprocessorDumpMode();
    if (!is_c or x.emit == .preprocessed) {
        pp.preserve_whitespace = true;
        if (is_c and d.line_commands) pp.linemarkers = .numeric_directives;
        switch (dump) {
            .macros_and_result, .macro_names_and_result => pp.store_macro_tokens = true,
            .result_only, .macros_only => {},
        }
    }
    try pp.preprocessSources(.{
        .main = source,
        .builtin = builtin,
        .command_line = macros,
        .imacros = d.imacros.items,
        .implicit_includes = d.implicit_includes.items,
    });
    if (dep) |*f| {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try f.write(&text.writer);
        var path_buf: [std.fs.max_name_bytes]u8 = undefined;
        try writeOut(job, try d.getDepFileName(source, &path_buf), text.written());
        // -M: only the list.
        if (d.dependencies.m and !d.dependencies.md) return;
    }
    if (d.diagnostics.errors != 0) return error.Failed;
    if (!is_c or x.emit == .preprocessed) {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try pp.prettyPrintTokens(&text.writer, dump);
        if (x.emit != .object) return writeOut(job, x.output, text.written());
        return assembleTo(job, x, text.written(), null);
    }
    var tree = try pp.parse();
    defer tree.deinit();
    if (d.diagnostics.errors != 0) return error.Failed;
    try generate(job, x, comp, &tree, source.path);
}

fn generate(job: *Job, x: *Flags, comp: *aro.Compilation, tree: *const aro.Tree, path: []const u8) Error!void {
    const t = job.target;
    const o = &x.o;
    o.pic = comp.code_gen_options.pic_level != .none;
    o.pie = comp.code_gen_options.is_pie;
    o.common = comp.code_gen_options.common;
    o.visibility = comp.langopts.default_symbol_visibility;
    o.debug_lines = comp.code_gen_options.debug == .dwarf;
    switch (comp.langopts.standard) {
        .c89, .gnu89, .iso9899 => o.gnu_inline = true,
        else => {},
    }
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(job.gpa);
        defer arena.deinit();
        var m: Module = .{
            .gpa = job.gpa,
            .arena = arena.allocator(),
            .tree = tree,
            .comp = comp,
            .arch = if (t.cpu.arch == .x86_64) .x86_64 else .aarch64,
            .format = switch (t.ofmt) {
                .coff => .coff,
                .macho => .macho,
                else => .elf,
            },
            .abi = if (t.cpu.arch == .x86_64)
                (if (t.os.tag == .windows or t.os.tag == .uefi) .win64 else .sysv)
            else if (t.os.tag.isDarwin()) .apple_arm64 else if (t.os.tag == .windows or t.os.tag == .uefi) .win_arm64 else .aapcs64,
            .features = features(&x.cpu),
            .lse = x.cpu.arch == .aarch64 and x.cpu.has(.aarch64, .lse),
            .o = o.*,
            .main_path = path,
            .out = .init(job.gpa),
        };
        defer m.deinit();
        m.run() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Reported => {
                const p = m.problem.?;
                const at = tree.tokens.items(.loc)[p.tok].expand(comp);
                try job.messages.append(job.arena, .{
                    .kind = .@"error",
                    .path = try job.arena.dupe(u8, at.path),
                    .line = at.line_no,
                    .column = at.col,
                    .text = try job.arena.dupe(u8, p.text),
                });
                return error.Failed;
            },
            error.NoSpace, error.Unsupported => return job.fail("the code generator cannot compile '{s}' yet", .{path}),
        };
        const text = m.out.written();
        if (x.emit == .assembly) return writeOut(job, x.output, text);
        return assembleTo(job, x, text, null) catch |e| {
            // Better no lines than no program.
            if (e == error.Failed and o.debug_lines) {
                o.debug_lines = false;
                _ = job.messages.pop();
                continue;
            }
            return e;
        };
    }
}

fn features(cpu: *const std.Target.Cpu) opt.select.Features {
    if (cpu.arch != .x86_64) return .{};
    return .{
        .avx = cpu.has(.x86, .avx),
        .avx2 = cpu.has(.x86, .avx2),
        .fma = cpu.has(.x86, .fma),
        .sse41 = cpu.has(.x86, .sse4_1),
        .bmi2 = cpu.has(.x86, .bmi2),
        .popcnt = cpu.has(.x86, .popcnt),
        .lzcnt = cpu.has(.x86, .lzcnt),
        .bmi = cpu.has(.x86, .bmi),
    };
}

// The object.

/// `path`: of the text, or null if its lines are not those of a file.
fn assembleTo(job: *Job, x: *const Flags, text: []const u8, path: ?[]const u8) Error!void {
    const gpa = job.gpa;
    const target: sig_asm.Target = .{
        .arch = if (job.target.cpu.arch == .x86_64) .x86_64 else .aarch64,
        .format = switch (job.target.ofmt) {
            .coff => .coff,
            .macho => .macho,
            else => .elf,
        },
    };
    var diag: sig_asm.Diag = .{};
    var size: usize = @max(sig_asm.memoryFor(text.len), 1 << 16);
    while (true) : (size *= 2) {
        if (size > 1 << 34) return job.fail("the assembly text is too large", .{});
        const mem = try gpa.alignedAlloc(u8, .@"16", size);
        defer gpa.free(mem);
        diag = .{};
        const out = sig_asm.assemble(text, .{ .target = target }, mem, &diag) catch |e| switch (e) {
            error.NoSpace => continue,
            error.Invalid, error.Unsupported => {
                const line = lineOf(text, diag.line);
                try job.messages.append(job.arena, .{
                    .kind = .@"error",
                    .path = if (path) |p| try job.arena.dupe(u8, p) else "",
                    .line = if (path != null) diag.line else 0,
                    .text = try std.fmt.allocPrint(job.arena, "assembler: {s}: {s}", .{ diag.message(), std.mem.trim(u8, line, " \t\r") }),
                });
                return error.Failed;
            },
        };
        var room: usize = text.len + (1 << 16);
        while (true) : (room *= 2) {
            if (room > 1 << 34) return job.fail("the object file is too large", .{});
            const buffer = try gpa.alloc(u8, room);
            defer gpa.free(buffer);
            const bytes = sig_asm.object.write(&out, target, buffer) catch |e| switch (e) {
                error.NoSpace => continue,
                error.Invalid, error.Unsupported => return job.fail("this object format cannot hold a relocation or section of the program", .{}),
            };
            return writeOut(job, x.output, bytes);
        }
    }
}

fn lineOf(text: []const u8, number: u32) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |line| : (n += 1) if (n == number) return line[0..@min(line.len, 200)];
    return "";
}

fn writeOut(job: *Job, path: ?[]const u8, bytes: []const u8) Error!void {
    const p = path orelse "-";
    if (eql(u8, p, "-")) {
        Io.File.stdout().writeStreamingAll(job.io, bytes) catch |e| return job.fail("cannot write: {t}", .{e});
        return;
    }
    Io.Dir.cwd().writeFile(job.io, .{ .sub_path = p, .data = bytes }) catch |e| return job.fail("cannot write '{s}': {t}", .{ p, e });
}

// Tests.

const testing = std.testing;

const Case = struct {
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    target: std.Target,

    fn init(comptime triple: []const u8) !Case {
        var c: Case = .{ .arena = .init(testing.allocator), .env = .init(testing.allocator), .target = undefined };
        errdefer c.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const query: std.Target.Query = try .parse(.{ .arch_os_abi = triple });
        c.target = try std.sig.system.resolveTargetQuery(testing.io, c.arena.allocator(), query, &diags);
        return c;
    }
    fn deinit(c: *Case) void {
        c.env.deinit();
        c.arena.deinit();
    }
    fn job(c: *Case, language: Language, args: []const []const u8) Job {
        return .{
            .gpa = testing.allocator,
            .arena = c.arena.allocator(),
            .io = testing.io,
            .environ_map = &c.env,
            .target = &c.target,
            .lib_dir = "lib",
            .language = language,
            .args = args,
        };
    }
};

/// The object or text made from `source`.
fn testCompile(c: *Case, source: []const u8, language: Language, extra: []const []const u8) ![]const u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = c.arena.allocator();
    const name = if (language == .c) "a.c" else "a.S";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = source });
    const in = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
    const out = try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/out", .{&tmp.sub_path});
    var j = c.job(language, try std.mem.concat(arena, []const u8, &.{ &.{in}, extra, &.{ "-o", out } }));
    compile(&j) catch |e| {
        for (j.messages.items) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
        return e;
    };
    return tmp.dir.readFileAlloc(testing.io, "out", arena, .unlimited);
}

test "flags: for Aro, for this compiler, and dropped" {
    var c: Case = try .init("x86_64-linux-musl");
    defer c.deinit();
    var j = c.job(.c, &.{
        "a.c",         "-target",                  "x86_64-unknown-linux-musl", "-Xclang",            "-target-cpu", "-Xclang",                "x86-64",
        "-DA=1",       "-I",                       "inc",                       "-Wa,--noexecstack", "-O2",         "-fsanitize=undefined",   "-fno-sanitize=undefined",
        "-MMD",        "-MF",                      "a.d",                       "-fwrapv",           "-mavx2",      "-frounding-math",        "-ffunction-sections",
        "-o",          "a.o",                      "-ftls-model=initial-exec",
    });
    var x: Flags = .{ .cpu = c.target.cpu };
    try flags(&j, &x);
    try testing.expectEqualStrings("a.c", x.source.?);
    try testing.expectEqualStrings("a.o", x.output.?);
    try testing.expect(x.o.optimize and x.o.wrapv and x.o.function_sections and !x.o.trap_undefined and !x.o.small);
    try testing.expect(x.o.tls_model.? == .@"initial-exec");
    try testing.expect(x.cpu.has(.x86, .avx2) and x.cpu.has(.x86, .avx));
    try testing.expect(any("-DA=1", x.aro.items) and any("inc", x.aro.items) and any("-MD", x.aro.items));
    try testing.expect(!any("-Wa,--noexecstack", x.aro.items) and !any("x86_64-unknown-linux-musl", x.aro.items));
}

test "flags: what would be missing is refused" {
    var c: Case = try .init("aarch64-linux-gnu");
    defer c.deinit();
    for ([_][]const u8{ "-fopenmp", "-fsanitize=address", "-emit-llvm" }) |flag| {
        var j = c.job(.c, &.{ "a.c", flag });
        try testing.expectError(error.Failed, compile(&j));
        try testing.expectEqual(1, j.messages.items.len);
    }
}

const test_source =
    \\struct pair { int a, b; };
    \\static const char *const names[] = { "one", "two" };
    \\extern int other(int, ...);
    \\int counter;
    \\int sum(struct pair *p, int n) {
    \\    int s = 0;
    \\    for (int i = 0; i < n; i++) s += p[i].a * p[i].b;
    \\    counter += s;
    \\    return other(n, names[n & 1], s, 1.5);
    \\}
    \\
;

test "C to an object, for every format" {
    inline for (.{
        .{ "x86_64-linux-gnu", "\x7fELF" },
        .{ "aarch64-linux-musl", "\x7fELF" },
        .{ "x86_64-windows-gnu", "\x64\x86" },
        .{ "aarch64-windows-gnu", "\x64\xaa" },
        .{ "x86_64-macos-none", "\xcf\xfa\xed\xfe" },
        .{ "aarch64-macos-none", "\xcf\xfa\xed\xfe" },
    }) |t| {
        inline for (.{ "-O0", "-O2" }) |level| {
            var c: Case = try .init(t[0]);
            defer c.deinit();
            try testing.expect(starts(u8, try testCompile(&c, test_source, .c, &.{ level, "-c" }), t[1]));
        }
    }
}

test "C to assembly" {
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    const text = try testCompile(&c, test_source, .c, &.{ "-O2", "-S" });
    try testing.expect(std.mem.find(u8, text, "sum:") != null);
    try testing.expect(std.mem.find(u8, text, "other") != null);
}

test "assembly with the preprocessor: comments that start with #" {
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    const text =
        \\#define LOAD(r) movq $1, r
        \\# this is no directive
        \\#ifdef __ASSEMBLER__
        \\.globl f
        \\f:
        \\    LOAD(%rax)
        \\    ret
        \\#endif
        \\
    ;
    try testing.expect(starts(u8, try testCompile(&c, text, .assembly_with_cpp, &.{"-c"}), "\x7fELF"));
}

test "errors have a place" {
    var c: Case = try .init("x86_64-linux-gnu");
    defer c.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.c", .data = "int f(void) {\n  return x;\n}\n" });
    const in = try std.fmt.allocPrint(c.arena.allocator(), ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path});
    var j = c.job(.c, &.{ in, "-c", "-o", "never" });
    try testing.expectError(error.Failed, compile(&j));
    try testing.expectEqual(2, j.messages.items[0].line);
}
