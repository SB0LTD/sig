//! `sig lld-link`: the command line of `link.exe` for `Linker.sig`. Build systems that call the linker
//! themselves use this, and so do objects of other compilers.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;

const CodeView = @import("../CodeView.sig");
const Image = @import("Image.sig");
const Linker = @import("Linker.sig");
const Pdb = @import("Pdb.sig");
const options = @import("options.sig");

const program_name = "lld-link";

/// What the command line says, before any input is read.
const Command = struct {
    /// In the order of the command line.
    inputs: std.ArrayList(Named) = .empty,
    /// In their order, without what the fields below have.
    settings: std.ArrayList(options.Setting) = .empty,
    library_paths: std.ArrayList([]const u8) = .empty,
    /// All archives are loaded as a whole.
    whole_archives: bool = false,
    machine: ?Linker.Machine = null,
    out: ?[]const u8 = null,
    definition_file: ?[]const u8 = null,
    import_library: ?[]const u8 = null,
    no_import_library: bool = false,
    manifest_file: ?[]const u8 = null,
    map: ?[]const u8 = null,
    has_map: bool = false,
    output_def: ?[]const u8 = null,
    is_dll: bool = false,
    is_mingw: bool = false,
    no_default_libs: bool = false,
    profile: bool = false,
    debug: Debug = .none,
    pdb: ?[]const u8 = null,
    /// How the image names its PDB.
    pdb_alternative: ?[]const u8 = null,
    reproducible: bool = false,
    build_id: bool = false,
    warnings_are_errors: bool = false,
    no_warnings: bool = false,
    verbose: bool = false,
    help: bool = false,
    problems: std.ArrayList([]const u8) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,

    const Debug = enum { none, pdb, dwarf };

    const Named = struct {
        name: []const u8,
        /// From `/defaultlib`, or a file.
        is_library: bool = false,
        whole_archive: bool = false,
    };

    fn fail(command: *Command, arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!void {
        try command.problems.append(arena, try arena.print(format, args));
    }

    fn warn(command: *Command, arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!void {
        try command.warnings.append(arena, try arena.print(format, args));
    }
};

/// The options that are not in `options.sig`.
const Name = enum {
    @"build-id",
    brepro,
    debug,
    def,
    defaultlib,
    dll,
    help,
    implib,
    ignore,
    lib,
    libpath,
    lldmap,
    lldmingw,
    machine,
    manifestfile,
    map,
    nodefaultlib,
    noimplib,
    out,
    @"output-def",
    pdb,
    pdbaltpath,
    profile,
    repro,
    verbose,
    wholearchive,
    wx,
};

/// They change how a linker works, not what it makes.
const silent = [_][]const u8{
    "nologo",        "errorlimit",    "errorreport", "threads",    "time",       "color-diagnostics",
    "demangle",      "cgthreads",     "incremental", "ilk",        "maxilksize", "mllvm",
    "ltcgout",       "lldltocache",   "lldignoreenv", "summary",
    "thinlto-jobs",  "lldltocachepolicy", "failifmismatchwarn", "pdbpagesize", "pdbthreads",
    // The checksum that it asks for is always there.
    "release",
};

/// They would change the output, and it is right without them.
const without_effect = [_][]const u8{
    "natvis", "pdbstream", "pdbsourcepath", "pdbstripped", "sourcelink", "ltcg", "assemblyresource",
    "guardsym", "emitpogophaseinfo", "pogosafemode", "inferasanlibs", "editandcontinue", "lto",
    "mapinfo", "arm64xsameaddress", "debugtype", "experimental", "ignoreidl", "tlbid", "tlbout", "midl",
    "idlout", "runtime-pseudo-reloc-v2",
};

/// The arguments with those of response files in their place.
fn expand(arena: Allocator, io: Io, args: []const []const u8, depth: usize, out: *std.ArrayList([]const u8), command: *Command) Allocator.Error!void {
    for (args) |arg| {
        const path = mem.cutPrefix(u8, arg, "@") orelse {
            try out.append(arena, arg);
            continue;
        };
        if (depth == 8) return command.fail(arena, "response files name each other: {s}", .{path});
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try command.fail(arena, "unable to read the response file '{s}': {t}", .{ path, err });
            continue;
        };
        const list = try splitText(arena, toUtf8(arena, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidText => {
                try command.fail(arena, "the response file '{s}' has damaged text", .{path});
                continue;
            },
        });
        try expand(arena, io, list, depth + 1, out, command);
    }
}

/// Splits a line as Windows does: quotes keep spaces, and `\"` is a quote.
fn splitText(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it: std.process.Args.IteratorGeneral(.{}) = try .init(arena, text);
    while (it.next()) |arg| try list.append(arena, arg);
    return list.items;
}

/// Tools of Microsoft write response and definition files in UTF-16.
fn toUtf8(arena: Allocator, bytes: []const u8) error{ OutOfMemory, InvalidText }![]const u8 {
    if (mem.cutPrefix(u8, bytes, "\xef\xbb\xbf")) |rest| return rest;
    if (!mem.startsWith(u8, bytes, "\xff\xfe")) return bytes;
    const units = try arena.alloc(u16, (bytes.len - 2) / 2);
    for (units, 0..) |*unit, i| unit.* = mem.readInt(u16, bytes[2 + (2 * i) ..][0..2], .little);
    return std.unicode.utf16LeToUtf8Alloc(arena, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidText,
    };
}

fn isOn(value: []const u8) bool {
    return !std.ascii.eqlIgnoreCase(value, "no");
}

fn machineByName(name: []const u8) ?Linker.Machine {
    const known = [_]struct { []const u8, Linker.Machine }{
        .{ "x64", .x86_64 },    .{ "amd64", .x86_64 },
        .{ "x86", .x86 },       .{ "i386", .x86 },
        .{ "arm64", .aarch64 },
    };
    for (known) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    return null;
}

fn isIn(list: []const []const u8, name: []const u8) bool {
    for (list) |known| if (std.ascii.eqlIgnoreCase(known, name)) return true;
    return false;
}

/// `/opt` has words for the optimizer that LLVM has inside of its linker.
fn withoutOptimizer(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = mem.splitScalar(u8, value, ',');
    while (it.next()) |word| {
        if (std.ascii.startsWithIgnoreCase(word, "lld") or std.ascii.startsWithIgnoreCase(word, "nolld") or
            std.ascii.eqlIgnoreCase(word, "lbr") or std.ascii.eqlIgnoreCase(word, "nolbr")) continue;
        if (out.items.len > 0) try out.append(arena, ',');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn parse(arena: Allocator, io: Io, args: []const []const u8, command: *Command) Allocator.Error!void {
    for (args) |arg| {
        if (arg.len == 0) continue;
        if (arg.len == 1 or (arg[0] != '/' and arg[0] != '-')) {
            try command.inputs.append(arena, .{ .name = arg });
            continue;
        }
        const text = if (mem.startsWith(u8, arg, "--")) arg[2..] else arg[1..];
        // `=` is for those that other linkers have as well.
        const end = mem.findAny(u8, text, ":=") orelse text.len;
        const name = text[0..end];
        const value = if (end < text.len) text[end + 1 ..] else "";
        if (options.find(name)) |id| {
            var setting: options.Setting = .{ .id = id, .value = value };
            if (id == .opt) {
                setting.value = try withoutOptimizer(arena, value);
                if (setting.value.len == 0) continue;
            }
            if (options.fileName(id, value)) |path| {
                setting.contents = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try command.fail(arena, "{s}: unable to read the file: {t}", .{ arg, err });
                    continue;
                };
                if (id != .stub) setting.contents = toUtf8(arena, setting.contents) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidText => {
                        try command.fail(arena, "{s}: damaged text", .{arg});
                        continue;
                    },
                };
            }
            try command.settings.append(arena, setting);
            continue;
        }
        var buffer: [16]u8 = undefined;
        const known: ?Name = if (name.len <= buffer.len) known: {
            const lower = buffer[0..name.len];
            std.ascii.lowerString(lower, name);
            break :known std.meta.stringToEnum(Name, lower);
        } else null;
        if (known) |id| {
            try apply(command, arena, arg, id, value);
        } else if (mem.eql(u8, name, "?")) {
            command.help = true;
        } else if (arg[0] == '/' and exists(io, arg)) {
            // An absolute path on other systems than Windows.
            try command.inputs.append(arena, .{ .name = arg });
        } else if (isIn(&silent, name)) {
            // Nothing to do.
        } else if (isIn(&without_effect, name)) {
            try command.warn(arena, "option {s} has no effect", .{arg});
        } else {
            try command.warn(arena, "unknown option {s} has no effect", .{arg});
        }
    }
}

fn apply(command: *Command, arena: Allocator, arg: []const u8, id: Name, value: []const u8) Allocator.Error!void {
    switch (id) {
        .out, .def, .implib, .manifestfile, .pdb, .pdbaltpath, .libpath, .defaultlib, .@"output-def" => if (value.len == 0)
            return command.fail(arena, "option {s} needs a value", .{arg}),
        else => {},
    }
    switch (id) {
        .out => command.out = value,
        .dll => command.is_dll = true,
        .lldmingw => command.is_mingw = true,
        .machine => command.machine = machineByName(value) orelse
            return command.fail(arena, "{s}: only X64, X86 and ARM64 are supported", .{arg}),
        .libpath => try command.library_paths.append(arena, value),
        .defaultlib => try command.inputs.append(arena, .{ .name = value, .is_library = true }),
        .nodefaultlib => if (value.len == 0) {
            command.no_default_libs = true;
        } else {
            try command.settings.append(arena, .{ .id = .disallowlib, .value = value });
        },
        .wholearchive => if (value.len == 0) {
            command.whole_archives = true;
        } else {
            try command.inputs.append(arena, .{ .name = value, .whole_archive = true });
        },
        .def => command.definition_file = value,
        .implib => command.import_library = value,
        .noimplib => command.no_import_library = true,
        .manifestfile => command.manifest_file = value,
        .@"output-def" => command.output_def = value,
        .map, .lldmap => {
            command.has_map = true;
            if (value.len > 0) command.map = value;
        },
        .debug => {
            if (value.len == 0 or isIn(&.{ "full", "fastlink", "ghash", "noghash", "pub", "yes" }, value)) {
                command.debug = .pdb;
            } else if (isIn(&.{ "dwarf", "symtab" }, value)) {
                command.debug = .dwarf;
            } else if (isIn(&.{ "none", "no" }, value)) {
                command.debug = .none;
            } else return command.fail(arena, "unknown kind of debug information in {s}", .{arg});
        },
        .pdb => command.pdb = value,
        .pdbaltpath => command.pdb_alternative = value,
        .profile => {
            command.profile = true;
            if (command.debug == .none) command.debug = .pdb;
        },
        .brepro, .repro => command.reproducible = isOn(value),
        .@"build-id" => command.build_id = isOn(value),
        .wx => command.warnings_are_errors = isOn(value),
        .ignore => {
            // Our warnings have no numbers. Only all of them can be silenced.
            if (std.ascii.eqlIgnoreCase(value, "all"))
                command.no_warnings = true
            else
                try command.warn(arena, "option {s} has no effect: the warnings of this linker have no numbers", .{arg});
        },
        .verbose => command.verbose = true,
        .help => command.help = true,
        .lib => return command.fail(arena, "use `sig lib` to make static libraries, not {s}", .{arg}),
    }
}

const Driver = struct {
    arena: Allocator,
    io: Io,
    command: *Command,
    /// `/libpath`, then those of the variable `LIB`.
    library_paths: []const []const u8,
    /// Lower-case names of what was loaded.
    loaded: std.hash_map.String(void) = .empty,

    fn readFile(driver: *const Driver, path: []const u8) error{OutOfMemory}!?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(driver.io, path, driver.arena, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    fn lookFor(driver: *const Driver, name: []const u8) error{OutOfMemory}!?Linker.Input {
        if (try driver.readFile(name)) |bytes| return .{ .path = name, .bytes = bytes };
        if (std.fs.path.isAbsolute(name)) return null;
        for (driver.library_paths) |directory| {
            const path = try std.fs.path.join(driver.arena, &.{ directory, name });
            if (try driver.readFile(path)) |bytes| return .{ .path = path, .bytes = bytes };
        }
        return null;
    }

    /// A file of the command line.
    fn open(driver: *Driver, name: []const u8, is_library: bool) error{OutOfMemory}!?Linker.Input {
        const arena = driver.arena;
        try driver.loaded.put(arena, try std.ascii.allocLowerString(arena, std.fs.path.basename(name)), {});
        if (try driver.lookFor(name)) |input| return input;
        const base_name = std.fs.path.basename(name);
        if (std.fs.path.extension(base_name).len == 0) {
            const full = try arena.print("{s}{s}", .{ name, if (is_library) ".lib" else ".obj" });
            if (try driver.lookFor(full)) |input| return input;
        }
        if (!driver.command.is_mingw) return null;
        // The libraries of MinGW have other names than Windows programs give them.
        const stem = std.fs.path.stem(base_name);
        for ([_][]const u8{ "lib{s}.dll.a", "lib{s}.a" }) |pattern| {
            const start, const end = mem.cut(u8, pattern, "{s}").?;
            const full = try mem.concat(arena, u8, &.{ start, stem, end });
            if (try driver.lookFor(full)) |input| return input;
        }
        return null;
    }

    fn find(context: *anyopaque, name: []const u8) Linker.Error!?Linker.Input {
        const driver: *Driver = @ptrCast(@alignCast(context));
        if (driver.loaded.contains(name)) return .{ .path = name, .bytes = "!<arch>\n" };
        return driver.open(name, true);
    }

    fn readMember(context: *anyopaque, archive: []const u8, name: []const u8) Linker.Error!?[]const u8 {
        const driver: *Driver = @ptrCast(@alignCast(context));
        const path = if (std.fs.path.isAbsolute(name))
            name
        else
            try std.fs.path.join(driver.arena, &.{ std.fs.path.dirname(archive) orelse ".", name });
        return driver.readFile(path);
    }
};

/// The processor of an object file, or of the first one in an archive.
fn machineOf(bytes: []const u8) ?Linker.Machine {
    if (mem.startsWith(u8, bytes, "!<arch>\n")) {
        var at: usize = 8;
        while (at + 60 <= bytes.len) {
            const size = std.fmt.parseUnsigned(usize, mem.trimEnd(u8, bytes[at + 48 ..][0..10], " "), 10) catch return null;
            const start = at + 60;
            if (size > bytes.len - start) return null;
            // The indexes and the long names.
            if (bytes[at] != '/' or std.ascii.isDigit(bytes[at + 1])) {
                if (machineOf(bytes[start..][0..size])) |machine| return machine;
            }
            at = start + size + (size & 1);
        }
        return null;
    }
    if (bytes.len < 20) return null;
    const first = mem.readInt(u16, bytes[0..2], .little);
    const number = if (first == 0 and mem.readInt(u16, bytes[2..4], .little) == 0xffff)
        mem.readInt(u16, bytes[6..8], .little)
    else
        first;
    return switch (number) {
        0x14c => .x86,
        0x8664 => .x86_64,
        0xaa64 => .aarch64,
        else => null,
    };
}

/// `args` are those after `lld-link`. Returns the exit code.
pub fn main(gpa: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map, args: []const []const u8) error{OutOfMemory}!u8 {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var command: Command = .{};
    var list: std.ArrayList([]const u8) = .empty;
    // `LINK` comes before the command line, `_LINK_` after it.
    if (environ_map) |map| if (map.get("LINK")) |text| try expand(arena, io, try splitText(arena, text), 0, &list, &command);
    try expand(arena, io, args, 0, &list, &command);
    if (environ_map) |map| if (map.get("_LINK_")) |text| try expand(arena, io, try splitText(arena, text), 0, &list, &command);
    try parse(arena, io, list.items, &command);

    if (command.help) {
        Io.File.stdout().writeStreamingAll(io, usage) catch return 1;
        return 0;
    }
    if (command.verbose) {
        var text: std.ArrayList(u8) = .empty;
        for (list.items) |arg| {
            try text.appendSlice(arena, arg);
            try text.append(arena, '\n');
        }
        Io.File.stderr().writeStreamingAll(io, text.items) catch {};
    }

    const lib_variable: []const u8 = if (environ_map) |map| map.get("LIB") orelse "" else "";
    var it = mem.tokenizeScalar(u8, lib_variable, ';');
    while (it.next()) |path| try command.library_paths.append(arena, path);

    const is_done = if (command.problems.items.len > 0) false else link(gpa, arena, io, &command) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LinkFailure => false,
    };
    try report(arena, io, &command);
    return if (is_done and command.problems.items.len == 0) 0 else 1;
}

fn report(arena: Allocator, io: Io, command: *Command) Allocator.Error!void {
    var text: std.ArrayList(u8) = .empty;
    const is_error = command.warnings_are_errors and command.warnings.items.len > 0;
    if (!command.no_warnings or is_error) for (command.warnings.items) |message| {
        try text.appendSlice(arena, try arena.print(program_name ++ ": {s}: {s}\n", .{ if (is_error) "error" else "warning", message }));
    };
    for (command.problems.items) |message| {
        try text.appendSlice(arena, try arena.print(program_name ++ ": error: {s}\n", .{message}));
    }
    Io.File.stderr().writeStreamingAll(io, text.items) catch {};
}

/// Links, and writes all files. False if there are problems in `command`.
fn link(gpa: Allocator, arena: Allocator, io: Io, command: *Command) Linker.Error!bool {
    if (command.inputs.items.len == 0) {
        try command.fail(arena, "no input files", .{});
        return false;
    }
    var driver: Driver = .{
        .arena = arena,
        .io = io,
        .command = command,
        .library_paths = command.library_paths.items,
    };

    // The same file can be there twice, once with `/wholearchive`.
    var whole: std.hash_map.String(void) = .empty;
    for (command.inputs.items) |input| if (input.whole_archive) try whole.put(arena, input.name, {});
    var seen: std.hash_map.String(void) = .empty;
    var inputs: std.ArrayList(Linker.Input) = .empty;
    var default_libs: std.ArrayList(Linker.Input) = .empty;
    for (command.inputs.items) |named| {
        if (named.is_library and command.no_default_libs) continue;
        if ((try seen.getOrPut(arena, named.name)).found_existing) continue;
        var input = try driver.open(named.name, named.is_library) orelse {
            try command.fail(arena, "file '{s}' was not found", .{named.name});
            continue;
        };
        input.whole_archive = command.whole_archives or whole.contains(named.name);
        try (if (named.is_library) &default_libs else &inputs).append(arena, input);
    }
    if (command.problems.items.len > 0) return false;
    // Those that the command line names come before those of `/defaultlib`.
    try inputs.appendSlice(arena, default_libs.items);

    const machine = command.machine orelse for (inputs.items) |input| {
        if (machineOf(input.bytes)) |machine| break machine;
    } else {
        try command.fail(arena, "none of the files says for what processor the image is: use /machine", .{});
        return false;
    };

    var import_hints: std.ArrayList(Linker.ImportHint) = .empty;
    var count: usize = 0;
    for (inputs.items) |input| {
        if (command.is_mingw and mem.startsWith(u8, input.bytes, "MZ")) {
            Image.addLibraryHints(arena, &import_hints, machine, input.bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidLibrary => try command.fail(arena, "{s}: damaged dynamic library", .{input.path}),
                error.OtherMachine => try command.fail(arena, "{s}: the dynamic library is for another processor", .{input.path}),
            };
            continue;
        }
        inputs.items[count] = input;
        count += 1;
    }
    inputs.shrinkRetainingCapacity(count);

    const o = try arena.create(Linker.Options);
    o.* = .{
        .machine = machine,
        .name = "",
        .is_dll = command.is_dll,
        .is_mingw = command.is_mingw,
        .no_default_libs = command.no_default_libs,
        .large_address_aware = machine != .x86,
        .gc_sections = command.debug == .none or command.profile,
        .dwarf = command.debug == .dwarf or (command.is_mingw and command.debug != .none),
        .reproducible = command.reproducible,
        .timestamp = if (command.reproducible) null else 0,
        .build_id = command.build_id,
        .import_hints = import_hints.items,
        .library_finder = .{ .context = &driver, .find = Driver.find },
        .member_reader = .{ .context = &driver, .read = Driver.readMember },
        .dos_stub = &@import("../Coff.sig").msdos_stub,
    };
    var has_fold = false;
    var given: Image.Given = .{ .image_base = false, .stack = false, .version = false };
    for (command.settings.items) |setting| {
        options.apply(arena, o, setting) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidOption => {
                try command.fail(arena, "wrong value for the option /{t}:{s}", .{ setting.id, setting.value });
                continue;
            },
        };
        switch (setting.id) {
            .base => given.image_base = true,
            .stack => given.stack = true,
            .version => given.version = true,
            .opt => if (std.ascii.findIgnoreCase(setting.value, "icf") != null) {
                has_fold = true;
            },
            else => {},
        }
    }
    // As `link.exe` does: equal functions share their code unless this is for a debugger.
    if (!has_fold) o.fold = if (o.gc_sections and !command.profile) .all else .none;
    if (o.subsystem) |subsystem| {
        if (subsystem >= 10 and subsystem <= 13 and o.image_base == null) o.image_base = 0;
    }

    if (command.definition_file) |path| {
        const bytes = try driver.readFile(path) orelse {
            try command.fail(arena, "unable to read '{s}'", .{path});
            return false;
        };
        const text = toUtf8(arena, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidText => {
                try command.fail(arena, "{s}: damaged text", .{path});
                return false;
            },
        };
        var problem: []const u8 = "";
        const exports = Image.applyDefinitions(arena, try arena.dupeSentinel(u8, text, 0), o, given, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                try command.fail(arena, "{s}: {s}", .{ path, problem });
                return false;
            },
        };
        o.exports = try mem.concat(arena, Linker.Export, &.{ o.exports, exports });
    }

    const out = command.out orelse if (o.name.len > 0) o.name else try arena.print("{s}{s}", .{
        std.fs.path.stem(command.inputs.items[0].name), if (command.is_dll) ".dll" else ".exe",
    });
    if (o.name.len == 0) o.name = std.fs.path.basename(out);
    if (std.fs.path.extension(o.name).len == 0) o.name = try arena.print("{s}{s}", .{ o.name, if (command.is_dll) ".dll" else ".exe" });
    const base = out[0 .. out.len - std.fs.path.extension(out).len];
    const pdb = command.pdb orelse try arena.print("{s}.pdb", .{base});
    if (command.debug == .pdb) {
        if (!CodeView.have_pdb) {
            try command.fail(arena, "this compiler was built without support for PDB files; link without /debug", .{});
            return false;
        }
        o.pdb_path = if (command.pdb_alternative) |text| try pdbName(arena, text, pdb, o.name) else pdb;
    }
    if (command.problems.items.len > 0) return false;

    const linker = try arena.create(Linker);
    linker.* = try .init(arena, o.*);
    const image = image: {
        for (inputs.items) |input| linker.addInput(input) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LinkFailure => break :image null,
        };
        break :image linker.link() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LinkFailure => null,
        };
    };
    try command.warnings.appendSlice(arena, linker.warnings.items);
    const bytes = image orelse {
        try command.problems.appendSlice(arena, linker.errors.items);
        return false;
    };
    if (command.warnings_are_errors and command.warnings.items.len > 0) return false;

    writeAll(gpa, arena, io, command, linker, bytes, out, base, pdb) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| {
            for (linker.errors.items) |text| try command.fail(arena, "{s}", .{text});
            if (command.problems.items.len == 0) try command.fail(arena, "unable to write an output file: {t}", .{e});
        },
    };
    return command.problems.items.len == 0;
}

/// `/pdbaltpath` can have the variables `%_PDB%` and `%_EXT%`.
fn pdbName(arena: Allocator, text: []const u8, pdb: []const u8, image: []const u8) Allocator.Error![]const u8 {
    const with_pdb = try mem.replaceOwned(u8, arena, text, "%_PDB%", std.fs.path.basename(pdb));
    return mem.replaceOwned(u8, arena, with_pdb, "%_EXT%", std.fs.path.extension(image));
}

fn writeAll(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    command: *Command,
    linker: *Linker,
    bytes: []const u8,
    out: []const u8,
    base: []const u8,
    pdb: []const u8,
) !void {
    const cwd = Io.Dir.cwd();
    // On other systems than Windows the image can be started when something helps it.
    writeOne(io, out, bytes, .executable_file) catch |err| return command.fail(arena, "unable to write '{s}': {t}", .{ out, err });
    if (CodeView.have_pdb) if (command.debug == .pdb) {
        Pdb.writeTo(gpa, io, cwd, pdb, linker) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return command.fail(arena, "unable to write '{s}': {t}", .{ pdb, err });
        };
    };
    if (try linker.sideBySideManifest()) |manifest| {
        const path = command.manifest_file orelse try arena.print("{s}.manifest", .{out});
        writeOne(io, path, manifest, .default_file) catch |err| return command.fail(arena, "unable to write '{s}': {t}", .{ path, err });
    }
    // GNU's linker only writes the library when it is asked to.
    const wants_library = command.import_library != null or
        (!command.is_mingw and (linker.exports.items.len > 0));
    if (wants_library and !command.no_import_library) {
        const path = command.import_library orelse try arena.print("{s}.lib", .{base});
        Image.writeImportLibrary(gpa, io, linker, linker.options.name, cwd, path) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return command.fail(arena, "unable to write '{s}': {t}", .{ path, err });
        };
    }
    if (command.has_map) try writeText(arena, io, command, linker, command.map orelse try arena.print("{s}.map", .{base}), false);
    if (command.output_def) |path| try writeText(arena, io, command, linker, path, true);
}

fn writeOne(io: Io, path: []const u8, bytes: []const u8, permissions: Io.File.Permissions) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes, .flags = .{ .permissions = permissions } });
}

fn writeText(arena: Allocator, io: Io, command: *Command, linker: *Linker, path: []const u8, definition_file: bool) !void {
    Image.writeList(io, path, linker, definition_file) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return command.fail(arena, "unable to write '{s}': {t}", .{ path, err });
    };
}

const usage =
    \\Usage: sig lld-link [options] [files]
    \\
    \\Links object files (.obj), libraries (.lib) and resources (.res) to a program or a dynamic
    \\library for Windows or UEFI. Takes the options of link.exe, with / or -, and @[file] with more
    \\of them. The variables LINK, _LINK_ and LIB have the meaning that they have for link.exe.
    \\
    \\  /out:[file]              Name of the image
    \\  /dll                     Make a dynamic library
    \\  /machine:[name]          X64, X86 or ARM64
    \\  /libpath:[directory]     Look for libraries there
    \\  /defaultlib:[name]       Link with a library
    \\  /nodefaultlib[:name]     Ignore the libraries that objects ask for, or one of them
    \\  /wholearchive[:file]     Take all objects of all libraries, or of one
    \\  /def:[file]              Module definition file
    \\  /export:[name]           Export a symbol
    \\  /implib:[file]           Name of the import library; /noimplib: none
    \\  /entry:[symbol]          Where the image starts; /noentry: nowhere
    \\  /subsystem:[name]        console, windows, native, posix, efi_application, ...
    \\  /debug[:kind]            Write a PDB file, or keep DWARF
    \\  /pdb:[file]              Name of the PDB file; /pdbaltpath: the name inside of the image
    \\  /opt:[no]ref,[no|safe]icf  Leave out what is not used, or what is there twice
    \\  /map[:file]              Write a list of sections and symbols
    \\  /brepro                  Equal inputs give equal bytes
    \\  /wx                      Warnings are errors
    \\
    \\Also: align, allowbind, allowisolation, alternatename, appcontainer, base, build-id, cetcompat,
    \\delay, delayload, dependentloadflag, disallowlib, driver, dynamicbase, failifmismatch,
    \\filealign, fixed, force, functionpadmin, guard, heap, highentropyva, include, integritycheck,
    \\largeaddressaware, manifest, manifestdependency, manifestfile, manifestinput, manifestuac,
    \\merge, nxcompat, order, osversion, output-def, profile, release, safeseh, section, stack, stub,
    \\swaprun, timestamp, tsaware, version, wrap.
    \\
;

const testing = std.testing;

test "reading the command line of link.exe" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const args = try splitText(arena,
        \\/NOLOGO "a b.obj" -out:"x y.exe" /LIBPATH:c:\lib /defaultlib:user32 /MACHINE:X64
        \\/opt:ref,lldlto=2 /opt:lldlto=3 /debug /pdbaltpath:%_PDB% /nodefaultlib:libc /unheard:1 /WX:NO
        \\/wholearchive:z.lib --build-id /brepro
    );
    var command: Command = .{};
    try parse(arena, testing.io, args, &command);
    try testing.expectEqual(@as(usize, 0), command.problems.items.len);
    try testing.expectEqual(@as(usize, 1), command.warnings.items.len);
    try testing.expectEqualStrings("a b.obj", command.inputs.items[0].name);
    try testing.expect(command.inputs.items[1].is_library);
    try testing.expect(command.inputs.items[2].whole_archive);
    try testing.expectEqualStrings("x y.exe", command.out.?);
    try testing.expectEqualStrings("c:\\lib", command.library_paths.items[0]);
    try testing.expectEqual(Linker.Machine.x86_64, command.machine.?);
    try testing.expectEqual(@as(usize, 2), command.settings.items.len);
    try testing.expectEqualStrings("ref", command.settings.items[0].value);
    try testing.expectEqual(options.Id.disallowlib, command.settings.items[1].id);
    try testing.expect(command.debug == .pdb and command.build_id and command.reproducible);
    try testing.expectEqualStrings("p.pdb", try pdbName(arena, command.pdb_alternative.?, "d/p.pdb", "a.exe"));

    try parse(arena, testing.io, &.{ "/machine:mips", "/out", "-lib", "/debug:some" }, &command);
    try testing.expectEqual(@as(usize, 4), command.problems.items.len);
}

test "text in UTF-16, and the processor of files" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    try testing.expectEqualStrings("/a", try toUtf8(arena, "\xff\xfe/\x00a\x00"));
    try testing.expectEqualStrings("/a", try toUtf8(arena, "\xef\xbb\xbf/a"));

    var object: [20]u8 = @splat(0);
    try testing.expectEqual(null, machineOf(&object));
    object[0..2].* = .{ 0x64, 0xaa };
    try testing.expectEqual(Linker.Machine.aarch64, machineOf(&object).?);
    const header = "a.obj/          0           0     0     644     20        `\n";
    try testing.expectEqual(@as(usize, 60), header.len);
    const archive = try mem.concat(arena, u8, &.{ "!<arch>\n", header, &object });
    try testing.expectEqual(Linker.Machine.aarch64, machineOf(archive).?);
}

test "a program from files" {
    if (@import("builtin").os.tag == .wasi) return error.SkipZigTest;
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.obj", .data = try Linker.testProgram(arena) });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const object = try std.fs.path.join(arena, &.{ directory, "a.obj" });
    const program = try std.fs.path.join(arena, &.{ directory, "b.exe" });
    const code = try main(testing.allocator, io, null, &.{
        object, try arena.print("/out:{s}", .{program}), "/export:mainCRTStartup", "/map", "/subsystem:console", "/dynamicbase:no",
    });
    try testing.expectEqual(@as(u8, 0), code);
    const image = try tmp.dir.readFileAlloc(io, "b.exe", arena, .unlimited);
    try testing.expect(mem.startsWith(u8, image, "MZ"));
    const map = try tmp.dir.readFileAlloc(io, "b.map", arena, .unlimited);
    try testing.expect(mem.find(u8, map, "mainCRTStartup") != null);
    const library = try tmp.dir.readFileAlloc(io, "b.lib", arena, .unlimited);
    try testing.expect(mem.startsWith(u8, library, "!<arch>\n"));
}
