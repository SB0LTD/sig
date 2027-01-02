//! The options of Clang and GCC that say something about the driver, or that are another way to say
//! what cfront.sig and cpp.sig know: both read the command line behind this file. The rules of make
//! (`-MD` and its family), `-v`, and the processors that one file asks for are here too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cfront = @import("cfront.sig");
const version = @import("version.sig");

const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cut = std.mem.cutPrefix;
const Job = cfront.Job;
const Flags = cfront.Flags;
const Error = cfront.Error;

/// The rule of make that is asked for.
pub const Dep = struct {
    on: bool = false,
    /// Only the rule, no object: -M and -MM.
    alone: bool = false,
    /// Headers of the system belong to it.
    system: bool = true,
    /// Rules without commands for the headers, so that make goes on when one is gone.
    phony: bool = false,
    nmake: bool = false,
    path: ?[]const u8 = null,
    targets: std.ArrayList(Target) = .empty,

    pub const Target = struct { name: []const u8, quote: bool };
};

/// Options whose word is the next argument, and that go on as they are.
const pairs = [_][]const u8{ "-target", "-x", "-D", "-U", "-I", "-o", "-isystem", "-iquote", "-idirafter", "-iframework", "-isysroot", "-F", "-mllvm", "--param", "-Xlinker", "-Xclangas", "--serialize-diagnostics", "-arch", "-z", "-T", "-u", "--embed-dir" };
/// They would write files that somebody reads.
const measures = [_][]const u8{ "--coverage", "-coverage", "-fprofile-arcs", "-ftest-coverage", "-fprofile-generate", "-fprofile-instr-generate", "-fcs-profile-generate", "-fcoverage-mapping" };

/// Replaces `job.args` by what the compilers know, and fills in `x`.
pub fn normalize(job: *Job, x: *Flags) Error!void {
    const arena = job.arena;
    const args = try flat(job);
    var out: std.ArrayList([]const u8) = .empty;
    var strict = false;
    var fast = false;
    var finite = false;
    var pack: ?[]const u8 = null;
    var prefix: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cfront.any(arg, &pairs)) {
            try out.append(arena, arg);
            i += 1;
            if (i < args.len) try out.append(arena, args[i]);
        } else if (cfront.any(arg, &.{ "-L", "-l", "-framework", "-rpath" })) {
            // For the linker.
            i += 1;
        } else if (eql(u8, arg, "-Xclang")) {
            i += 1;
            if (i == args.len) break;
            if (eql(u8, args[i], "-emit-pch")) {
                x.header = true;
            } else if (eql(u8, args[i], "-include-pch")) {
                // Its file is the next word behind another -Xclang.
                if (i + 2 < args.len and eql(u8, args[i + 1], "-Xclang")) {
                    try out.appendSlice(arena, &.{ "-include", args[i + 2] });
                    i += 2;
                }
            } else if (eql(u8, args[i], "-fsyntax-only")) {
                x.check = true;
            } else try out.appendSlice(arena, &.{ arg, args[i] });
        } else if (try @import("cpp_modules.sig").option(job, &x.modules, arg)) {
            // One of those for modules.
        } else if (eql(u8, arg, "-emit-pch")) {
            x.header = true;
        } else if (try word(job, args, &i, "-include-pch")) |file| {
            // Ours are text; see `writeHeader`.
            try out.appendSlice(arena, &.{ "-include", file });
        } else if (try word(job, args, &i, "--include")) |file| {
            try out.appendSlice(arena, &.{ "-include", cut(u8, file, "=") orelse file });
        } else if (try word(job, args, &i, "-include")) |file| {
            try out.appendSlice(arena, &.{ "-include", file });
        } else if (try word(job, args, &i, "-imacros")) |file| {
            try out.appendSlice(arena, &.{ "-imacros", file });
        } else if (try word(job, args, &i, "-iprefix")) |p| {
            prefix = p;
        } else if (try word(job, args, &i, "-iwithprefixbefore")) |p| {
            try out.appendSlice(arena, &.{ "-I", try std.mem.concat(arena, u8, &.{ prefix, p }) });
        } else if (try word(job, args, &i, "-iwithprefix")) |p| {
            try out.appendSlice(arena, &.{ "-idirafter", try std.mem.concat(arena, u8, &.{ prefix, p }) });
        } else if (cut(u8, arg, "--sysroot")) |rest| {
            const dir = cut(u8, rest, "=") orelse next: {
                i += 1;
                if (i == args.len) return job.fail("expected a path behind --sysroot", .{});
                break :next args[i];
            };
            try out.appendSlice(arena, &.{ "-isysroot", dir });
        } else if (try word(job, args, &i, "-MT")) |t| {
            try x.dep.targets.append(arena, .{ .name = t, .quote = false });
        } else if (try word(job, args, &i, "-MQ")) |t| {
            try x.dep.targets.append(arena, .{ .name = t, .quote = true });
        } else if (try word(job, args, &i, "-MF")) |p| {
            x.dep.path = p;
        } else if (cfront.any(arg, &.{ "-M", "-MM", "-MD", "-MMD", "--dependencies", "--user-dependencies", "--write-dependencies", "--write-user-dependencies" })) {
            x.dep.on = true;
            x.dep.system = !(starts(u8, arg, "-MM") or std.mem.endsWith(u8, arg, "user-dependencies"));
            if (cfront.any(arg, &.{ "-M", "-MM", "--dependencies", "--user-dependencies" })) x.dep.alone = true;
        } else if (eql(u8, arg, "-MP") or eql(u8, arg, "--print-missing-file-dependencies-phony")) {
            x.dep.phony = true;
        } else if (eql(u8, arg, "-MV")) {
            x.dep.nmake = true;
        } else if (eql(u8, arg, "-MG") or eql(u8, arg, "--print-missing-file-dependencies")) {
            return job.fail("'{s}' is not supported: every header has to be there", .{arg});
        } else if (try word(job, args, &i, "-MJ")) |_| {
            try warn(job, "'-MJ' has no effect: no compilation database is written", .{});
        } else if (eql(u8, arg, "-fsyntax-only")) {
            x.check = true;
        } else if (eql(u8, arg, "-v") or eql(u8, arg, "--verbose")) {
            x.verbose = true;
        } else if (eql(u8, arg, "-###")) {
            x.dry = true;
        } else if (eql(u8, arg, "-ansi") or eql(u8, arg, "--ansi")) {
            strict = true;
            try out.append(arena, if (job.language == .cpp or job.language == .objcpp) "-std=c++98" else "-std=c89");
        } else if (cut(u8, arg, "--std=")) |name| {
            strict = !starts(u8, name, "gnu");
            try out.append(arena, try std.mem.concat(arena, u8, &.{ "-std=", name }));
        } else if (starts(u8, arg, "-traditional")) {
            return job.fail("'{s}' is not supported", .{arg});
        } else if (eql(u8, arg, "-Ofast")) {
            fast = true;
            try out.append(arena, "-O3");
        } else if (eql(u8, arg, "-ffast-math") or eql(u8, arg, "-fno-fast-math")) {
            fast = arg[2] == 'f';
            finite = fast;
        } else if (eql(u8, arg, "-ffinite-math-only") or eql(u8, arg, "-fno-finite-math-only")) {
            finite = arg[2] == 'f';
        } else if (cut(u8, arg, "-fpack-struct")) |rest| {
            pack = if (rest.len == 0) "1" else rest[1..];
            const n = std.fmt.parseInt(u32, pack.?, 10) catch 0;
            if (n == 0 or n > 16 or !std.math.isPowerOfTwo(n)) return job.fail("the number in '{s}' is no alignment", .{arg});
        } else if (eql(u8, arg, "-fno-pack-struct")) {
            pack = null;
        } else if (eql(u8, arg, "-fshort-wchar") or eql(u8, arg, "-fno-short-wchar")) {
            x.short_wchar = arg[2] == 's';
        } else if (eql(u8, arg, "-fopenmp-simd")) {
            // A hint for the vectorizer, and its pragmas are nothing else.
        } else if (cfront.anyStart(arg, &measures) or eql(u8, arg, "-pg") or eql(u8, arg, "-p")) {
            try warn(job, "'{s}' has no effect: the program does not count what it runs", .{arg});
        } else if (general(job.target, arg)) {
            x.o.general_only = true;
            if (!job.target.cpu.arch.isAarch64()) for (x.cpu.arch.allFeaturesList()) |f| {
                if (cfront.anyStart(f.llvm_name orelse continue, &.{ "sse", "ssse", "avx", "fma", "f16c" })) x.cpu.features.removeFeature(f.index);
            };
        } else if (cut(u8, arg, "-march=") orelse cut(u8, arg, "-mcpu=")) |name| {
            try processor(job, x, arg, name);
        } else if (starts(u8, arg, "-mmcu=")) {
            // The target's processor is this one already.
        } else if (eql(u8, arg, "-Xassembler")) {
            i += 1;
            if (i < args.len) try assembler(job, x, args[i .. i + 1]);
        } else if (cut(u8, arg, "-Wa,")) |list| {
            var words: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, list, ',');
            while (it.next()) |w| try words.append(arena, w);
            try assembler(job, x, words.items);
        } else {
            if (cut(u8, arg, "-std=")) |name| strict = !starts(u8, name, "gnu");
            try out.append(arena, arg);
        }
    }
    // `--precompile` goes the way of precompiled headers through the compiler, and is something else.
    if (x.modules.only) x.header = false;
    // Headers of systems show less then.
    if (strict and (job.language == .c or job.language == .objc)) try x.text.appendSlice(arena, "#define __STRICT_ANSI__ 1\n");
    if (fast) {
        finite = true;
        try x.text.appendSlice(arena, "#define __FAST_MATH__ 1\n");
    }
    if (finite) try x.text.appendSlice(arena, "#undef __FINITE_MATH_ONLY__\n#define __FINITE_MATH_ONLY__ 1\n");
    if (pack) |n| if (!job.language.isAssembly()) try x.text.print(arena, "#pragma pack({s})\n", .{n});
    job.args = out.items;
}

fn warn(job: *Job, comptime fmt: []const u8, args: anytype) Error!void {
    try job.messages.append(job.arena, .{ .kind = .warning, .text = try std.fmt.allocPrint(job.arena, fmt, args) });
}

/// Without `-Wp,` and `-Xpreprocessor`: their words are options like the others.
fn flat(job: *Job) Error![]const []const u8 {
    const arena = job.arena;
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < job.args.len) : (i += 1) {
        const arg = job.args[i];
        if (eql(u8, arg, "-Xpreprocessor")) {
            i += 1;
            if (i < job.args.len) try out.append(arena, job.args[i]);
        } else if (cut(u8, arg, "-Wp,")) |list| {
            var it = std.mem.splitScalar(u8, list, ',');
            var rule = false;
            while (it.next()) |w| {
                // GCC's own driver writes the file behind it: `-Wp,-MD,a.d`.
                if (rule and w.len != 0 and w[0] != '-') try out.append(arena, "-MF");
                rule = eql(u8, w, "-MD") or eql(u8, w, "-MMD");
                if (w.len != 0) try out.append(arena, w);
            }
        } else try out.append(arena, arg);
    }
    return out.items;
}

/// The word of an option, in the same or in the next argument.
fn word(job: *Job, args: []const []const u8, i: *usize, name: []const u8) Error!?[]const u8 {
    const rest = cut(u8, args[i.*], name) orelse return null;
    if (rest.len != 0) return rest;
    if (i.* + 1 == args.len) return job.fail("expected a word behind '{s}'", .{name});
    i.* += 1;
    return args[i.*];
}

/// Options of the assembler.
fn assembler(job: *Job, x: *Flags, words: []const []const u8) Error!void {
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (w.len == 0) continue;
        if (eql(u8, w, "--defsym") or eql(u8, w, "-defsym")) {
            i += 1;
            if (i == words.len) return job.fail("expected a name behind '-Wa,--defsym'", .{});
            const at = std.mem.findScalar(u8, words[i], '=') orelse return job.fail("expected '=' in '-Wa,--defsym,{s}'", .{words[i]});
            // In the line of the first one, so that errors keep their numbers.
            try x.asm_text.print(job.arena, "{s} = {s}; ", .{ words[i][0..at], words[i][at + 1 ..] });
        } else if (eql(u8, w, "-I")) {
            i += 1;
        } else if (cfront.any(w, &.{ "--noexecstack", "--execstack", "-mthumb", "-W", "--no-warn", "--warn", "--fatal-warnings", "-k", "--32", "--64", "--keep-locals", "-L", "-Qy", "-Qn", "-g", "--gdwarf-2", "-many", "-n" }) or
            cfront.anyStart(w, &.{ "-march=", "-mcpu=", "-mfpu=", "-mabi=", "-mtune=", "-mfloat-abi=", "-meabi=", "-mimplicit-it=", "-gdwarf", "--gdwarf", "-mrelax", "--mrelax", "-mx86-used-note", "--compress-debug-sections", "-compress-debug-sections", "-mbig-obj", "-mpower", "-mppc", "-me5", "-I", "-a" }))
        {
            // The assembler knows every instruction, and the rest is about messages and notes.
        } else try warn(job, "the assembler does not know '{s}': it has no effect", .{w});
    }
}

/// Whether the option leaves only the general registers.
fn general(target: *const std.Target, arg: []const u8) bool {
    const arch = target.cpu.arch;
    if (arch != .x86_64 and arch != .x86 and !arch.isAarch64()) return false;
    if (eql(u8, arg, "-mgeneral-regs-only")) return true;
    // Floats without SSE would travel in other registers than those of the ABI.
    return (arch == .x86_64 or @import("../codegen/general_only.sig").needed(target)) and cfront.any(arg, &.{ "-mno-sse", "-mno-sse2", "-msoft-float" });
}

/// Code for general registers only must not have others in it: the kernel that asks for this would
/// destroy those of a program.
pub fn checkGeneral(job: *Job, text: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var name: []const u8 = "";
    // What the program writes itself is its own matter: it may have saved them (`marks` of Module.sig).
    var own = false;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (eql(u8, line, "#APP") or eql(u8, line, "#NO_APP")) own = line[1] == 'A';
        if (own) continue;
        if (line[0] != '\t') {
            if (std.mem.findScalar(u8, line, ':')) |end| if (line[0] != '.') {
                name = line[0..end];
            };
            continue;
        }
        // What the assembler's text has no name for.
        const raw = switch (job.target.cpu.arch) {
            .aarch64, .aarch64be => cut(u8, line, "\t.inst "),
            .riscv64, .riscv32, .loongarch64, .loongarch32 => cut(u8, line, "\t.word "),
            .riscv64be, .riscv32be => cut(u8, line, "\t.insn 4, "),
            .mips, .mipsel, .mipsr6, .mipsr6el, .mips64, .mips64el, .mips64r6, .mips64r6el, .powerpc, .powerpc64, .powerpc64le, .sparc, .sparc64 => cut(u8, line, "\t.long 0x"),
            // Each line is one instruction.
            .s390x => cut(u8, line, "\t.short 0x"),
            else => null,
        };
        if (line.len < 2 or (line[1] == '.' and raw == null)) continue;
        const found = switch (job.target.cpu.arch) {
            .x86_64, .x86 => std.mem.find(u8, line, "%xmm") != null or std.mem.find(u8, line, "%ymm") != null or std.mem.find(u8, line, "%zmm") != null or std.mem.find(u8, line, "%mm") != null or
                // All names that begin so are the x87's, but for those that save and load everything.
                (starts(u8, line, "\tf") and !starts(u8, line, "\tfxsave") and !starts(u8, line, "\tfxrstor")),
            // The generator has no instruction for what the processor or the convention has not: these
            // are the texts that a front end wrote.
            .riscv64, .riscv32, .riscv64be, .riscv32be, .loongarch64, .loongarch32 => raw == null and ((line[1] == 'f' and !starts(u8, line, "\tfence")) or starts(u8, line, "\tmovgr2f") or starts(u8, line, "\tmovfr2") or starts(u8, line, "\tmovfcsr")),
            .mips, .mipsel, .mipsr6, .mipsr6el, .mips64, .mips64el, .mips64r6, .mips64r6el => if (raw) |w| mipsFloat(std.fmt.parseInt(u32, std.mem.trim(u8, w, " "), 16) catch 0) else numbered(line, "$f"),
            .powerpc, .powerpc64, .powerpc64le => if (raw) |w|
                ppcFloat(std.fmt.parseInt(u32, std.mem.trim(u8, w, " "), 16) catch 0)
            else for ([_][]const u8{ "\tf", "\tlf", "\tstf", "\txs", "\txv", "\txx", "\tlxv", "\tstxv", "\tlxs", "\tstxs", "\tmtvsr", "\tmfvsr" }) |x| {
                if (starts(u8, line, x)) break true;
            } else false,
            .sparc, .sparc64 => if (raw) |w| sparcFloat(std.fmt.parseInt(u32, std.mem.trim(u8, w, " "), 16) catch 0) else numbered(line, "%f"),
            .s390x => if (raw) |w| zFloat(std.fmt.parseInt(u8, w[0..@min(2, w.len)], 16) catch 0) else numbered(line, "%f"),
            // Its own instructions are words that say nothing one by one.
            .m68k => starts(u8, line, "\tf"),
            else => if (raw) |w| vectorWord(std.fmt.parseInt(u32, std.mem.trim(u8, w, " "), 0) catch 0) else vectorRegister(line),
        };
        if (found) return job.fail("'{s}' needs a float or vector register, and the options allow only general ones: {s}", .{ name, std.mem.trim(u8, line, "\t ") });
    }
}
/// Of ARM64: arithmetic of floats and vectors, and loads and stores of their registers.
fn vectorWord(w: u32) bool {
    return (w >> 25) & 7 == 7 or ((w >> 25) & 5 == 4 and (w >> 26) & 1 == 1);
}
/// Of MIPS: the first coprocessor, and loads and stores of its registers.
fn mipsFloat(w: u32) bool {
    return switch (w >> 26) {
        0x11, 0x13, 0x31, 0x35, 0x39, 0x3d => true,
        else => false,
    };
}
/// Of PowerPC: the operations of floats and vectors, loads and stores of them, also with an index,
/// and moves between the two kinds of registers.
fn ppcFloat(w: u32) bool {
    return switch (w >> 26) {
        4, 48...55, 57, 59, 60, 61, 63 => true,
        31 => switch ((w >> 1) & 0x3ff) {
            51, 115, 179, 211, 243, 535, 567, 599, 631, 663, 695, 727, 759, 855, 887, 983 => true,
            else => false,
        },
        else => false,
    };
}
/// Of SPARC: jumps by the conditions of floats, operations of them, and their loads and stores.
fn sparcFloat(w: u32) bool {
    const op3 = (w >> 19) & 0x3f;
    return switch (w >> 30) {
        0 => (w >> 22) & 7 == 5 or (w >> 22) & 7 == 6,
        2 => op3 == 0x34 or op3 == 0x35,
        3 => (op3 >= 0x20 and op3 < 0x28) or (op3 >= 0x30 and op3 < 0x38),
        else => false,
    };
}
/// Of z/Architecture, by the first byte of an instruction.
fn zFloat(first: u8) bool {
    return switch (first) {
        0x20...0x3f, 0x60, 0x67...0x70, 0x78...0x7f, 0xb3, 0xe7, 0xed => true,
        else => false,
    };
}
/// Whether an operand is a register whose name is `kind` and a number.
fn numbered(line: []const u8, kind: []const u8) bool {
    var from: usize = 1;
    while (std.mem.findPos(u8, line, from, kind)) |at| {
        from = at + kind.len;
        if (from < line.len and std.ascii.isDigit(line[from]) and std.mem.findScalar(u8, " \t,([", line[at - 1]) != null) return true;
    }
    return false;
}
fn vectorRegister(line: []const u8) bool {
    // The names of branch targets are not registers.
    if (starts(u8, line, "\tb\t") or starts(u8, line, "\tbl\t") or starts(u8, line, "\tb ") or starts(u8, line, "\tbl ")) return false;
    var i: usize = 1;
    while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
    var before: u8 = ' ';
    while (i < line.len) : (i += 1) {
        const c = line[i];
        defer before = c;
        if (std.mem.findScalar(u8, "vqdshb", c) == null) continue;
        if (std.mem.findScalar(u8, " \t,[{", before) == null) continue;
        var end = i + 1;
        while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
        if (end == i + 1 or end > i + 3) continue;
        if (end == line.len or std.mem.findScalar(u8, " \t,.]}", line[end]) != null) return true;
    }
    return false;
}

/// `-march=` and `-mcpu=` of one file: what this processor has besides the target's.
fn processor(job: *Job, x: *Flags, arg: []const u8, name: []const u8) Error!void {
    const arch = job.target.cpu.arch;
    if (arch == .avr or eql(u8, name, "native") or eql(u8, name, "generic")) return;
    var known = false;
    if (arch.isRiscv()) {
        if (cut(u8, name, "rv64") orelse cut(u8, name, "rv32")) |letters| {
            known = true;
            var parts = std.mem.splitScalar(u8, letters, '_');
            const singles = parts.first();
            for (singles, 0..) |c, k| {
                if (c == 'g') {
                    for ([_][]const u8{ "m", "a", "f", "d" }) |f| known = feature(x, f) and known;
                } else if (c == 'z' or c == 'x' or c == 's') {
                    // The first long name may follow without a line.
                    known = feature(x, singles[k..]) and known;
                    break;
                } else if (c != 'i') known = feature(x, singles[k .. k + 1]) and known;
            }
            while (parts.next()) |p| known = feature(x, p) and known;
        }
    } else {
        var parts = std.mem.splitScalar(u8, name, '+');
        const base = parts.first();
        known = model(x, base) or feature(x, base);
        if (!known) {
            // armv8.2-a is the feature v8.2a.
            if (cut(u8, base, "armv")) |v| {
                var buf: [16]u8 = undefined;
                if (v.len < buf.len) {
                    buf[0] = 'v';
                    var n: usize = 1;
                    for (v) |c| if (c != '-') {
                        buf[n] = c;
                        n += 1;
                    };
                    known = feature(x, buf[0..n]);
                }
            }
        }
        while (parts.next()) |p| {
            // The target decides about less.
            if (starts(u8, p, "no")) continue;
            const Name = struct { []const u8, []const u8 };
            const said = for ([_]Name{ .{ "simd", "neon" }, .{ "fp", "fp-armv8" }, .{ "fp16", "fullfp16" }, .{ "crypto", "aes" }, .{ "rng", "rand" }, .{ "memtag", "mte" } }) |n| {
                if (eql(u8, p, n[0])) break n[1];
            } else p;
            known = feature(x, said) and known;
            if (eql(u8, p, "crypto")) known = feature(x, "sha2") and known;
        }
    }
    x.cpu.features.populateDependencies(arch.allFeaturesList());
    if (!known) try warn(job, "not all of '{s}' is known here: the code is for the target's processor", .{arg});
}
fn feature(x: *Flags, name: []const u8) bool {
    for (x.cpu.arch.allFeaturesList()) |f| if (eql(u8, f.llvm_name orelse continue, name)) {
        x.cpu.features.addFeature(f.index);
        return true;
    };
    return false;
}
fn model(x: *Flags, name: []const u8) bool {
    for (x.cpu.arch.allCpuModels()) |m| {
        if (!eql(u8, m.llvm_name orelse m.name, name) and !eql(u8, m.name, name)) continue;
        x.cpu.features.addFeatureSet(m.features);
        return true;
    }
    return false;
}

// The rule of make.

/// `files`: what was read, the source first.
pub fn writeRule(job: *Job, x: *const Flags, source: []const u8, files: []const []const u8) Error!void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(job.gpa);
    const gpa = job.gpa;
    const nmake = x.dep.nmake;
    const named = job.named orelse x.output;
    if (x.dep.targets.items.len == 0) {
        const stem = std.fs.path.stem(source);
        const target = if (!x.dep.alone and named != null) named.? else try std.fmt.allocPrint(job.arena, "{s}{s}", .{ stem, job.target.ofmt.fileExt(job.target.cpu.arch) });
        try escaped(gpa, &text, target);
    } else for (x.dep.targets.items, 0..) |t, k| {
        if (k != 0) try text.append(gpa, ' ');
        if (t.quote) try escaped(gpa, &text, t.name) else try text.appendSlice(gpa, t.name);
    }
    try text.append(gpa, ':');
    for (files, 0..) |f, k| {
        if (repeated(files, k)) continue;
        try text.appendSlice(gpa, " \\\n  ");
        try prerequisite(gpa, &text, f, nmake);
    }
    try text.append(gpa, '\n');
    if (x.dep.phony) for (files, 0..) |f, k| {
        if (k == 0 or repeated(files, k)) continue;
        try prerequisite(gpa, &text, f, nmake);
        try text.appendSlice(gpa, ":\n");
    };
    if (x.dep.path) |p| {
        // With -M the text would have gone to the output.
        if (x.dep.alone) if (x.output) |o| try cfront.writeOut(job, o, "");
        return cfront.writeOut(job, p, text.items);
    }
    if (x.dep.alone) return cfront.writeOut(job, x.output, text.items);
    const base = named orelse std.fs.path.stem(source);
    const extension = std.fs.path.extension(base);
    return cfront.writeOut(job, try std.fmt.allocPrint(job.arena, "{s}.d", .{base[0 .. base.len - extension.len]}), text.items);
}
fn repeated(files: []const []const u8, k: usize) bool {
    if (eql(u8, files[k], "<stdin>")) return true;
    for (files[0..k]) |f| if (eql(u8, f, files[k])) return true;
    return false;
}
fn escaped(gpa: Allocator, text: *std.ArrayList(u8), path: []const u8) Error!void {
    for (path, 0..) |c, i| {
        switch (c) {
            ' ', '\t' => {
                try text.append(gpa, '\\');
                // Those in front of it stand for themselves only twice.
                var j = i;
                while (j != 0 and path[j - 1] == '\\') : (j -= 1) try text.append(gpa, '\\');
            },
            '$' => try text.append(gpa, '$'),
            '#' => try text.append(gpa, '\\'),
            else => {},
        }
        try text.append(gpa, c);
    }
}
fn prerequisite(gpa: Allocator, text: *std.ArrayList(u8), path: []const u8, nmake: bool) Error!void {
    if (!nmake) return escaped(gpa, text, path);
    if (std.mem.findAny(u8, path, " #${}^!") == null) return text.appendSlice(gpa, path);
    try text.print(gpa, "\"{s}\"", .{path});
}

// -v and precompiled headers.

/// What CMake reads the directories of headers from.
pub fn describe(job: *Job, x: *const Flags) Error!void {
    const arena = job.arena;
    const triple = @import("../triple.sig").tripleForTarget(arena, job.target) catch return error.OutOfMemory;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, try version.text(arena, job.target, triple, job.lib_dir));
    try text.appendSlice(arena, " \"sig\" \"-cc1\"");
    for (job.args) |a| try text.print(arena, " \"{s}\"", .{a});
    try text.append(arena, '\n');
    if (!x.dry) {
        try text.appendSlice(arena, "#include \"...\" search starts here:\n");
        try directories(arena, &text, job.args, &.{"-iquote"});
        try text.appendSlice(arena, "#include <...> search starts here:\n");
        try directories(arena, &text, job.args, &.{"-I"});
        try directories(arena, &text, job.args, &.{"-isystem"});
        try directories(arena, &text, job.args, &.{"-idirafter"});
        try text.appendSlice(arena, "End of search list.\n");
    }
    std.debug.print("{s}", .{text.items});
}
fn directories(arena: Allocator, text: *std.ArrayList(u8), args: []const []const u8, names: []const []const u8) Error!void {
    var i: usize = 0;
    while (i < args.len) : (i += 1) for (names) |name| {
        const rest = cut(u8, args[i], name) orelse continue;
        if (rest.len == 0) i += 1;
        if (i == args.len) return;
        try text.print(arena, " {s}\n", .{if (rest.len != 0) rest else args[i]});
        break;
    };
}

/// A precompiled header is a file that includes the header, whatever directory it is used from.
/// The header has been read without an error before.
pub fn writeHeader(job: *Job, x: *const Flags, source: []const u8) Error!void {
    const arena = job.arena;
    const cwd = std.sig.getResolvedCwd(job.io, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return job.fail("cannot find the working directory: {t}", .{e}),
    };
    const path = try std.fs.path.resolveAlloc(arena, &.{ cwd, source });
    return cfront.writeOut(job, x.output, try std.fmt.allocPrint(arena, "#include \"{s}\"\n", .{path}));
}

// Tests.

const testing = std.testing;

fn testJob(arena: Allocator, target: *const std.Target, env: *const std.process.Environ.Map, args: []const []const u8) Job {
    return .{ .gpa = testing.allocator, .arena = arena, .io = testing.io, .environ_map = env, .target = target, .lib_dir = "lib", .language = .c, .args = args };
}
fn testTarget(arena: Allocator, comptime triple: []const u8) !std.Target {
    var diags: std.sig.system.ResolveTargetDiagnostics = .none;
    return std.sig.system.resolveTargetQuery(testing.io, arena, try .parse(.{ .arch_os_abi = triple }), &diags);
}

test "options of the preprocessor and of make" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const target = try testTarget(a.allocator(), "x86_64-linux-musl");
    var job = testJob(a.allocator(), &target, &env, &.{
        "a.c",  "-Wp,-MMD,out.d,-DA=1", "-MP",        "-MT",         "one",       "-MQ", "two $x", "-Xpreprocessor", "-DB",
        "-ansi", "-ffast-math",          "-fsyntax-only", "-fpack-struct=2", "-include-pch", "h.pch", "-v",
    });
    var x: Flags = .{ .cpu = target.cpu };
    try normalize(&job, &x);
    try testing.expect(x.dep.on and !x.dep.system and x.dep.phony and x.check and x.verbose);
    try testing.expectEqualStrings("out.d", x.dep.path.?);
    try testing.expectEqual(2, x.dep.targets.items.len);
    const want = [_][]const u8{ "a.c", "-DA=1", "-DB", "-std=c89", "-include", "h.pch" };
    try testing.expectEqual(want.len, job.args.len);
    for (want, job.args) |w, g| try testing.expectEqualStrings(w, g);
    try testing.expectEqualStrings("#define __STRICT_ANSI__ 1\n#define __FAST_MATH__ 1\n#undef __FINITE_MATH_ONLY__\n#define __FINITE_MATH_ONLY__ 1\n#pragma pack(2)\n", x.text.items);
}

test "the processor of one file" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    {
        const target = try testTarget(a.allocator(), "x86_64-linux-musl");
        var job = testJob(a.allocator(), &target, &env, &.{ "-mno-sse", "-march=x86-64-v3" });
        var x: Flags = .{ .cpu = target.cpu };
        try normalize(&job, &x);
        try testing.expect(x.cpu.has(.x86, .avx2) and x.o.general_only);
        try testing.expectEqual(0, job.messages.items.len);
        try checkGeneral(&job, "f:\n\tmovq %rax, %rbx\n");
        try checkGeneral(&job, "f:\n#APP\n\tmovups %xmm0, (%rbx)\n#NO_APP\n\tfxsave (%rdi)\n");
        for ([_][]const u8{ "f:\n\tmovups %xmm0, (%rbx)\n", "f:\n#APP\n\tnop\n#NO_APP\n\tfildll (%rcx)\n" }) |text| {
            try testing.expectError(error.Failed, checkGeneral(&job, text));
        }
    }
    const target = try testTarget(a.allocator(), "aarch64-linux-musl");
    var job = testJob(a.allocator(), &target, &env, &.{ "-march=armv8.2-a+crc", "-mgeneral-regs-only" });
    var x: Flags = .{ .cpu = target.cpu };
    try normalize(&job, &x);
    try testing.expect(x.cpu.has(.aarch64, .crc) and x.cpu.has(.aarch64, .v8_2a));
    try testing.expectEqual(0, job.messages.items.len);
    try checkGeneral(&job, "f:\n\tbl d0\n\tadd x0, x0, #1\n\tldr x1, [x2]\n");
    try testing.expectError(error.Failed, checkGeneral(&job, "f:\n\tstp q0, q1, [x0]\n"));
    const other = try testTarget(a.allocator(), "mips-linux-musleabi");
    var soft = testJob(a.allocator(), &other, &env, &.{});
    // addu, lw; a function whose name looks like a register.
    try checkGeneral(&soft, "f:\n\t.long 0x00a42021\n\t.long 0x8fbf001c\n\tjal x$f1\n\tmove $fp, $sp\n");
    // add.d and ldc1
    for ([_][]const u8{ "f:\n\t.long 0x46221000\n", "f:\n\t.long 0xd4a00000\n", "f:\n\tmtc1 $4, $f12\n" }) |text| try testing.expectError(error.Failed, checkGeneral(&soft, text));
}
