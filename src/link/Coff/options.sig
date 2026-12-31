//! Linker options that only the linker for Windows knows, with their reader: those of `link.exe`
//! (`/delayload:x.dll`, also with `-`), and those that GNU's `ld` has for MinGW (`--delayload x.dll`).
//! `sig build-exe` and friends take them with a `-`, `sig cc` behind `-Wl,`, and `Driver.sig` all
//! of `link.exe`.

const std = @import("std");
const mem = std.mem;
const fatal = std.process.fatal;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Linker = @import("Linker.sig");
const directives = @import("directives.sig");

/// The names are those of `link.exe`, except for what only GNU's linker has.
pub const Id = enum {
    @"align",
    allowbind,
    allowisolation,
    alternatename,
    appcontainer,
    @"auto-import",
    base,
    cetcompat,
    delay,
    delayload,
    dependentloadflag,
    disallowlib,
    driver,
    dynamicbase,
    entry,
    @"exclude-libs",
    @"exclude-symbols",
    @"export",
    @"export-all-symbols",
    failifmismatch,
    filealign,
    fixed,
    force,
    functionpadmin,
    guard,
    heap,
    highentropyva,
    include,
    integritycheck,
    kernel,
    @"kill-at",
    largeaddressaware,
    @"major-os-version",
    manifest,
    manifestdependency,
    manifestinput,
    manifestuac,
    merge,
    @"minor-os-version",
    noentry,
    noseh,
    nxcompat,
    opt,
    order,
    osversion,
    @"runtime-pseudo-reloc",
    safeseh,
    section,
    stack,
    @"stdcall-fixup",
    stub,
    subsystem,
    swaprun,
    timestamp,
    tsaware,
    version,
    wrap,
};

pub const Setting = struct {
    id: Id,
    value: []const u8 = "",
    /// What is in the file that `value` names.
    contents: []const u8 = "",
};

pub const Error = error{ OutOfMemory, InvalidOption };

fn lower(buffer: []u8, text: []const u8) ?[]const u8 {
    if (text.len > buffer.len) return null;
    const out = buffer[0..text.len];
    std.ascii.lowerString(out, text);
    return out;
}

/// The option of that name, in upper or lower case.
pub fn find(name: []const u8) ?Id {
    var buffer: [32]u8 = undefined;
    return std.meta.stringToEnum(Id, lower(&buffer, name) orelse return null);
}

/// Whether `value` of the option is, or has, the name of a file that has to be read.
pub fn fileName(id: Id, value: []const u8) ?[]const u8 {
    return switch (id) {
        .manifestinput, .stub => value,
        .order => mem.cutPrefix(u8, value, "@"),
        else => null,
    };
}

fn isOn(value: []const u8) error{InvalidOption}!bool {
    if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(value, "no")) return false;
    return error.InvalidOption;
}

fn setFlag(flags: *u16, flag: u16, on: bool) void {
    if (on) flags.* |= flag else flags.* &= ~flag;
}

fn parseNumber(comptime T: type, text: []const u8) error{InvalidOption}!T {
    return std.fmt.parseUnsigned(T, text, 0) catch return error.InvalidOption;
}

fn append(comptime T: type, arena: Allocator, list: []const T, item: T) Allocator.Error![]const T {
    const longer = try arena.alloc(T, list.len + 1);
    @memcpy(longer[0..list.len], list);
    longer[list.len] = item;
    return longer;
}

fn pair(value: []const u8) error{InvalidOption}![2][]const u8 {
    const key, const rest = mem.cutScalar(u8, value, '=') orelse return error.InvalidOption;
    if (key.len == 0 or rest.len == 0) return error.InvalidOption;
    return .{ key, rest };
}

fn parseVersion(value: []const u8) error{InvalidOption}!struct { u16, u16 } {
    const major, const minor = mem.cutScalar(u8, value, '.') orelse .{ value, "0" };
    return .{
        std.fmt.parseUnsigned(u16, major, 10) catch return error.InvalidOption,
        std.fmt.parseUnsigned(u16, minor, 10) catch return error.InvalidOption,
    };
}

/// Changes `o` to what the setting says. What it needs stays in `arena`.
pub fn apply(arena: Allocator, o: *Linker.Options, setting: Setting) Error!void {
    const value = setting.value;
    switch (setting.id) {
        .@"align" => o.section_alignment = try parseNumber(u32, value),
        .filealign => o.file_alignment = try parseNumber(u32, value),
        .allowbind => setFlag(&o.extra_dll_flags, 0x800, !try isOn(value)),
        .allowisolation => setFlag(&o.extra_dll_flags, 0x200, !try isOn(value)),
        .appcontainer => setFlag(&o.extra_dll_flags, 0x1000, try isOn(value)),
        .integritycheck => setFlag(&o.extra_dll_flags, 0x80, try isOn(value)),
        .noseh => setFlag(&o.extra_dll_flags, 0x400, try isOn(value)),
        .alternatename => {
            const names_ = try pair(value);
            for (o.alternate_names) |given| {
                if (mem.eql(u8, given[0], names_[0]) and !mem.eql(u8, given[1], names_[1])) return error.InvalidOption;
            }
            o.alternate_names = try append([2][]const u8, arena, o.alternate_names, names_);
        },
        .@"auto-import" => o.auto_import = try isOn(value),
        .@"runtime-pseudo-reloc" => o.pseudo_relocs = try isOn(value),
        .@"stdcall-fixup" => o.stdcall_fixup = try isOn(value),
        .@"kill-at" => o.kill_at = try isOn(value),
        .@"export-all-symbols" => o.export_all = try isOn(value),
        .base => {
            const address, _ = directives.parseSizes(value) catch return error.InvalidOption;
            o.image_base = address;
        },
        .cetcompat => o.cet_compatible = try isOn(value),
        .delay => if (std.ascii.eqlIgnoreCase(value, "unload")) {
            o.delay_unload = true;
        } else if (!std.ascii.eqlIgnoreCase(value, "nobind")) return error.InvalidOption,
        .delayload => {
            if (value.len == 0) return error.InvalidOption;
            o.delay_load = try append([]const u8, arena, o.delay_load, value);
        },
        .dependentloadflag => o.dependent_load_flags = if (value.len == 0)
            // Only the system directory.
            0x800
        else
            try parseNumber(u16, value),
        .disallowlib => {
            if (value.len == 0) return error.InvalidOption;
            o.disallowed_libs = try append([]const u8, arena, o.disallowed_libs, value);
        },
        .driver => {
            if (o.subsystem == null) o.subsystem = Linker.Subsystem.native;
            if (std.ascii.eqlIgnoreCase(value, "wdm")) {
                o.extra_dll_flags |= 0x2000;
            } else if (std.ascii.eqlIgnoreCase(value, "uponly")) {
                o.extra_characteristics |= 0x4000;
            } else if (value.len > 0) return error.InvalidOption;
        },
        .kernel => {
            if (value.len > 0) return error.InvalidOption;
            if (o.subsystem == null) o.subsystem = Linker.Subsystem.native;
        },
        .dynamicbase => o.dynamic_base = try isOn(value),
        .entry => {
            if (value.len == 0) return error.InvalidOption;
            o.entry = .{ .named = value };
        },
        .noentry => {
            if (value.len > 0) return error.InvalidOption;
            o.entry = .disabled;
        },
        .@"exclude-libs" => {
            var it = mem.tokenizeAny(u8, value, ",:");
            while (it.next()) |name| o.excluded_libs = try append([]const u8, arena, o.excluded_libs, name);
        },
        .@"exclude-symbols" => {
            var it = mem.tokenizeAny(u8, value, ",:");
            while (it.next()) |name| o.excluded_symbols = try append([]const u8, arena, o.excluded_symbols, name);
        },
        .@"export" => {
            const e: Linker.Export = Linker.Export.parse(value) catch return error.InvalidOption;
            o.exports = try append(Linker.Export, arena, o.exports, e);
        },
        .failifmismatch => {
            const setting_ = try pair(value);
            for (o.mismatch_values) |given| {
                if (mem.eql(u8, given[0], setting_[0]) and !mem.eql(u8, given[1], setting_[1])) return error.InvalidOption;
            }
            o.mismatch_values = try append([2][]const u8, arena, o.mismatch_values, setting_);
        },
        .fixed => o.relocatable = !try isOn(value),
        .force => if (value.len == 0) {
            o.force_unresolved = true;
            o.force_multiple = true;
        } else if (std.ascii.eqlIgnoreCase(value, "unresolved")) {
            o.force_unresolved = true;
        } else if (std.ascii.eqlIgnoreCase(value, "multiple")) {
            o.force_multiple = true;
        } else return error.InvalidOption,
        .functionpadmin => o.function_pad = if (value.len > 0) try parseNumber(u16, value) else switch (o.machine) {
            .x86 => 5,
            .x86_64 => 6,
            .aarch64 => 12,
        },
        .guard => {
            var it = mem.splitScalar(u8, value, ',');
            while (it.next()) |word| {
                const Word = enum { no, cf, nocf, longjmp, nolongjmp, ehcont, noehcont };
                var buffer: [16]u8 = undefined;
                const lower_word = lower(&buffer, word) orelse return error.InvalidOption;
                switch (std.meta.stringToEnum(Word, lower_word) orelse return error.InvalidOption) {
                    .no, .nocf => o.guard_control_flow = false,
                    .cf => o.guard_control_flow = true,
                    .longjmp => {
                        o.guard_control_flow = true;
                        o.guard_longjmp = true;
                    },
                    .nolongjmp => o.guard_longjmp = false,
                    .ehcont => {
                        o.guard_control_flow = true;
                        o.guard_ehcont = true;
                    },
                    .noehcont => o.guard_ehcont = false,
                }
            }
        },
        .heap => {
            const reserve, const commit = directives.parseSizes(value) catch return error.InvalidOption;
            o.heap_reserve = reserve;
            if (commit) |size| o.heap_commit = size;
        },
        .stack => {
            const reserve, const commit = directives.parseSizes(value) catch return error.InvalidOption;
            o.stack_reserve = reserve;
            if (commit) |size| o.stack_commit = size;
        },
        .highentropyva => o.high_entropy_va = try isOn(value),
        .largeaddressaware => o.large_address_aware = try isOn(value),
        .nxcompat => o.nx_compatible = try isOn(value),
        .tsaware => o.terminal_server_aware = try isOn(value),
        .include => {
            if (value.len == 0) return error.InvalidOption;
            o.include = try append([]const u8, arena, o.include, value);
        },
        .manifest => if (value.len == 0) {
            o.manifest.kind = .file;
        } else if (std.ascii.eqlIgnoreCase(value, "no")) {
            o.manifest.kind = .no;
        } else {
            const kind, const id = mem.cutScalar(u8, value, ',') orelse .{ value, "" };
            if (!std.ascii.eqlIgnoreCase(kind, "embed")) return error.InvalidOption;
            o.manifest.kind = .embedded;
            if (id.len > 0) {
                if (id.len < 4 or !std.ascii.eqlIgnoreCase(id[0..3], "id=")) return error.InvalidOption;
                o.manifest.id = try parseNumber(u16, id[3..]);
            }
        },
        .manifestdependency => {
            if (value.len == 0) return error.InvalidOption;
            o.manifest.dependencies = try append([]const u8, arena, o.manifest.dependencies, value);
        },
        .manifestinput => {
            // One manifest is completed by the linker. Several have to be put together by the user.
            if (o.manifest.input != null) return error.InvalidOption;
            o.manifest.input = setting.contents;
        },
        .manifestuac => if (std.ascii.eqlIgnoreCase(value, "no")) {
            o.manifest.execution_level = null;
        } else if (value.len > 0 and !std.ascii.eqlIgnoreCase(value, "yes")) {
            o.manifest.execution_level = value;
        },
        .merge => {
            const from_to = try pair(value);
            for (from_to) |name| for ([_][]const u8{ ".rsrc", ".reloc", ".tls" }) |fixed| {
                if (mem.eql(u8, name, fixed)) return error.InvalidOption;
            };
            o.merges = try append([2][]const u8, arena, o.merges, from_to);
        },
        .opt => {
            var it = mem.splitScalar(u8, value, ',');
            while (it.next()) |word| {
                if (std.ascii.eqlIgnoreCase(word, "ref")) {
                    o.gc_sections = true;
                } else if (std.ascii.eqlIgnoreCase(word, "noref")) {
                    o.gc_sections = false;
                } else if (std.ascii.eqlIgnoreCase(word, "noicf")) {
                    o.fold = .none;
                } else if (std.ascii.eqlIgnoreCase(word, "safeicf")) {
                    o.fold = .safe;
                } else if (std.ascii.startsWithIgnoreCase(word, "icf")) {
                    // The number of rounds. This linker goes on until nothing changes.
                    if (word.len > 3) {
                        if (word[3] != '=') return error.InvalidOption;
                        _ = try parseNumber(u32, word[4..]);
                    }
                    o.fold = .all;
                } else return error.InvalidOption;
            }
        },
        .order => {
            if (setting.contents.len == 0) return error.InvalidOption;
            var list: std.ArrayList([]const u8) = .empty;
            try list.appendSlice(arena, o.order);
            var lines = mem.splitAny(u8, setting.contents, "\r\n");
            while (lines.next()) |line| {
                const end = mem.findScalar(u8, line, ';') orelse line.len;
                const name = mem.trim(u8, line[0..end], " \t");
                if (name.len > 0) try list.append(arena, name);
            }
            o.order = list.items;
        },
        .osversion => {
            o.os_major, o.os_minor = try parseVersion(value);
        },
        .@"major-os-version" => o.os_major = try parseNumber(u16, value),
        .@"minor-os-version" => o.os_minor = try parseNumber(u16, value),
        .version => {
            o.version_major, o.version_minor = try parseVersion(value);
        },
        .safeseh => o.safe_handlers = if (try isOn(value)) .required else .no,
        .section => {
            const name, const letters = mem.cutScalar(u8, value, ',') orelse return error.InvalidOption;
            const flags = directives.parseSectionFlags(letters) catch return error.InvalidOption;
            o.section_flags = try append(Linker.SectionFlags, arena, o.section_flags, .{ .name = name, .flags = flags });
        },
        .stub => {
            const stub = setting.contents;
            if (stub.len < 64 or !mem.startsWith(u8, stub, "MZ")) return error.InvalidOption;
            // The header of Windows starts at a multiple of 8.
            const padded = try arena.alloc(u8, mem.alignForward(usize, stub.len, 8));
            @memcpy(padded[0..stub.len], stub);
            @memset(padded[stub.len..], 0);
            o.dos_stub = padded;
        },
        .subsystem => {
            const subsystem = directives.Subsystem.parse(value) catch return error.InvalidOption;
            o.subsystem = subsystem.value;
            if (subsystem.major) |major| {
                o.subsystem_major = major;
                o.subsystem_minor = subsystem.minor orelse 0;
            }
        },
        .swaprun => {
            var it = mem.splitScalar(u8, value, ',');
            while (it.next()) |word| {
                if (std.ascii.eqlIgnoreCase(word, "cd")) {
                    o.extra_characteristics |= 0x400;
                } else if (std.ascii.eqlIgnoreCase(word, "net")) {
                    o.extra_characteristics |= 0x800;
                } else return error.InvalidOption;
            }
        },
        .timestamp => o.timestamp = try parseNumber(u32, value),
        .wrap => {
            if (value.len == 0) return error.InvalidOption;
            o.wrap = try append([]const u8, arena, o.wrap, value);
        },
    }
}

/// Options that `link.exe` and other linkers have, and that change nothing here.
const without_effect = [_]struct { []const u8, []const u8 }{
    .{ "insert-timestamp", "the time in the image is 0, or made from its contents with -Brepro" },
};

const GnuOption = struct {
    []const u8,
    Id,
    /// Null: the next argument.
    ?[]const u8,
};

const gnu_options = [_]GnuOption{
    .{ "appcontainer", .appcontainer, "" },
    .{ "delayload", .delayload, null },
    .{ "disable-appcontainer", .appcontainer, "no" },
    .{ "disable-auto-import", .@"auto-import", "no" },
    .{ "disable-dynamicbase", .dynamicbase, "no" },
    .{ "disable-forceinteg", .integritycheck, "no" },
    .{ "disable-high-entropy-va", .highentropyva, "no" },
    .{ "disable-large-address-aware", .largeaddressaware, "no" },
    .{ "disable-no-bind", .allowbind, "" },
    .{ "disable-no-isolation", .allowisolation, "" },
    .{ "disable-no-seh", .noseh, "no" },
    .{ "disable-nxcompat", .nxcompat, "no" },
    .{ "disable-reloc-section", .fixed, "" },
    .{ "disable-runtime-pseudo-reloc", .@"runtime-pseudo-reloc", "no" },
    .{ "disable-stdcall-fixup", .@"stdcall-fixup", "no" },
    .{ "disable-tsaware", .tsaware, "no" },
    .{ "enable-auto-import", .@"auto-import", "" },
    .{ "enable-reloc-section", .fixed, "no" },
    .{ "enable-runtime-pseudo-reloc", .@"runtime-pseudo-reloc", "" },
    .{ "enable-runtime-pseudo-reloc-v2", .@"runtime-pseudo-reloc", "" },
    .{ "enable-stdcall-fixup", .@"stdcall-fixup", "" },
    .{ "exclude-all-symbols", .@"export-all-symbols", "no" },
    .{ "exclude-libs", .@"exclude-libs", null },
    .{ "exclude-symbols", .@"exclude-symbols", null },
    .{ "export-all-symbols", .@"export-all-symbols", "" },
    .{ "file-alignment", .filealign, null },
    .{ "forceinteg", .integritycheck, "" },
    .{ "guard-cf", .guard, "cf" },
    .{ "guard-longjmp", .guard, "longjmp" },
    .{ "heap", .heap, null },
    .{ "high-entropy-va", .highentropyva, "" },
    .{ "kill-at", .@"kill-at", "" },
    .{ "large-address-aware", .largeaddressaware, "" },
    .{ "major-os-version", .@"major-os-version", null },
    .{ "minor-os-version", .@"minor-os-version", null },
    .{ "no-bind", .allowbind, "no" },
    .{ "no-guard-cf", .guard, "nocf" },
    .{ "no-guard-longjmp", .guard, "nolongjmp" },
    .{ "no-insert-timestamp", .timestamp, "0" },
    .{ "no-isolation", .allowisolation, "no" },
    .{ "no-seh", .noseh, "" },
    .{ "section-alignment", .@"align", null },
    .{ "wdmdriver", .driver, "wdm" },
};

/// What the command line of `sig` has for the linker of Windows, in its order.
pub const Options = struct {
    settings: std.ArrayList(Setting) = .empty,
    /// Where to write the list of all sections and symbols.
    map: ?[]const u8 = null,
    /// Where to write the exports as a module definition file.
    output_def: ?[]const u8 = null,
    /// The hash of a cached output cannot say that these files are missing: this number is different
    /// every time if one is wanted.
    nonce: u64 = 0,

    pub fn any(options: *const Options) bool {
        return options.settings.items.len > 0 or options.map != null or options.output_def != null;
    }

    /// False if `arg` is not one of these options. `args` has its parameters:
    /// `fn nextOrFatal(*@This()) []const u8`.
    pub fn parse(options: *Options, arena: Allocator, io: Io, arg: []const u8, args: anytype) Allocator.Error!bool {
        const gnu_text: ?[]const u8 = if (mem.startsWith(u8, arg, "-Map")) arg[1..] else mem.cutPrefix(u8, arg, "--");
        if (gnu_text) |text| {
            const equals = mem.findScalar(u8, text, '=');
            const name = text[0 .. equals orelse text.len];
            const inline_value: ?[]const u8 = if (equals) |at| text[at + 1 ..] else null;
            if (mem.eql(u8, name, "Map")) {
                options.map = inline_value orelse args.nextOrFatal();
                io.random(mem.asBytes(&options.nonce));
                return true;
            }
            if (mem.eql(u8, name, "output-def")) {
                options.output_def = inline_value orelse args.nextOrFatal();
                io.random(mem.asBytes(&options.nonce));
                return true;
            }
            for (without_effect) |entry| if (mem.eql(u8, name, entry[0])) {
                std.log.warn("{s} has no effect: {s}", .{ arg, entry[1] });
                return true;
            };
            for (gnu_options) |entry| {
                if (!mem.eql(u8, name, entry[0])) continue;
                if (entry[2]) |value| {
                    if (inline_value != null) fatal("{s} takes no value", .{name});
                    try options.add(arena, io, arg, .{ .id = entry[1], .value = value });
                } else {
                    try options.add(arena, io, arg, .{ .id = entry[1], .value = inline_value orelse args.nextOrFatal() });
                }
                return true;
            }
            return false;
        }
        if (arg.len < 2 or (arg[0] != '/' and arg[0] != '-')) return false;
        const name, const value = mem.cutScalar(u8, arg[1..], ':') orelse .{ arg[1..], "" };
        const id = find(name) orelse {
            if (!std.ascii.eqlIgnoreCase(name, "map") or arg[0] != '/' or value.len == 0) return false;
            options.map = value;
            io.random(mem.asBytes(&options.nonce));
            return true;
        };
        // With `-` and without a value it could be an option of another tool, `-driver` for example.
        if (arg[0] == '-' and value.len == 0 and mem.findScalar(u8, arg, ':') == null) return false;
        try options.add(arena, io, arg, .{ .id = id, .value = value });
        return true;
    }

    fn add(options: *Options, arena: Allocator, io: Io, arg: []const u8, given: Setting) Allocator.Error!void {
        var setting = given;
        if (fileName(setting.id, setting.value)) |path| {
            setting.contents = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch |err|
                fatal("{s}: unable to read {q}: {t}", .{ arg, path, err });
        }
        // Mistakes are said now and not when everything is compiled.
        var scratch: Linker.Options = .{ .machine = .x86_64, .name = "" };
        for (options.settings.items) |earlier| {
            if (earlier.id == setting.id) apply(arena, &scratch, earlier) catch {};
        }
        apply(arena, &scratch, setting) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidOption => fatal("wrong value for a linker option: {s}{s}{s}", .{
                arg,
                if (mem.findScalar(u8, arg, ':') == null and setting.value.len > 0) " " else "",
                if (mem.findScalar(u8, arg, ':') == null) setting.value else "",
            }),
        };
        try options.settings.append(arena, setting);
    }

    /// Everything was checked by `parse`, except for what depends on the output.
    pub fn applyAll(options: *const Options, arena: Allocator, o: *Linker.Options) Error!void {
        for (options.settings.items) |setting| try apply(arena, o, setting);
    }

    pub fn has(options: *const Options, id: Id) bool {
        for (options.settings.items) |setting| if (setting.id == id) return true;
        return false;
    }

    pub fn hash(options: *const Options, man: *std.Build.Cache.Manifest) void {
        man.hash.add(options.settings.items.len);
        for (options.settings.items) |setting| {
            man.hash.add(setting.id);
            man.hash.addBytes(setting.value);
            man.hash.addBytes(setting.contents);
        }
        man.hash.add(options.nonce);
    }
};

const testing = std.testing;

test "options of link.exe and of GNU's linker" {
    const Args = struct {
        args: []const []const u8,
        fn nextOrFatal(it: *@This()) []const u8 {
            defer it.args = it.args[1..];
            return it.args[0];
        }
    };
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var options: Options = .{};
    var args: Args = .{ .args = &.{
        "/DELAYLOAD:user32.dll", "--delayload",         "gdi32.dll",         "/guard:cf,ehcont",
        "--no-seh",              "--file-alignment=16", "-section:.shared,rws", "/opt:noref,icf=3",
        "/manifest:embed,id=3",  "/fixed:no",           "--exclude-symbols", "a,b",
        "/swaprun:cd,net",       "/functionpadmin",     "/osversion:10.1",   "/export:f=g,@4",
    } };
    try testing.expect(!options.any());
    while (args.args.len > 0) try testing.expect(try options.parse(arena, testing.io, args.nextOrFatal(), &args));
    try testing.expect(options.any() and options.has(.guard) and !options.has(.base));

    var o: Linker.Options = .{ .machine = .x86_64, .name = "a.exe" };
    try options.applyAll(arena, &o);
    try testing.expectEqual(@as(usize, 2), o.delay_load.len);
    try testing.expectEqualStrings("gdi32.dll", o.delay_load[1]);
    try testing.expect(o.guard_control_flow and o.guard_ehcont and o.guard_longjmp);
    try testing.expectEqual(@as(u16, 0x400), o.extra_dll_flags);
    try testing.expectEqual(@as(u16, 0xc00), o.extra_characteristics);
    try testing.expectEqual(@as(u32, 16), o.file_alignment);
    try testing.expectEqualStrings(".shared", o.section_flags[0].name);
    try testing.expectEqual(@as(u32, 0xd000_0000), o.section_flags[0].flags);
    try testing.expect(!o.gc_sections and o.fold == .all and o.relocatable);
    try testing.expectEqual(@as(?u16, 3), o.manifest.id);
    try testing.expectEqualStrings("b", o.excluded_symbols[1]);
    try testing.expectEqual(@as(u32, 6), o.function_pad);
    try testing.expectEqual(@as(u16, 10), o.os_major);
    try testing.expectEqual(@as(u16, 4), o.exports[0].ordinal);

    var none: Args = .{ .args = &.{} };
    for ([_][]const u8{ "-lfoo", "--unheard-of", "/unheard:of", "-driver", "file.obj", "-map" }) |other|
        try testing.expect(!try options.parse(arena, testing.io, other, &none));
}

test "wrong values" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var o: Linker.Options = .{ .machine = .x86_64, .name = "a.exe" };
    for ([_]Setting{
        .{ .id = .@"align", .value = "many" },     .{ .id = .fixed, .value = "maybe" },
        .{ .id = .opt, .value = "ref,fast" },      .{ .id = .guard, .value = "" },
        .{ .id = .merge, .value = ".rsrc=.data" }, .{ .id = .section, .value = ".text" },
        .{ .id = .section, .value = ".text,q" },   .{ .id = .manifest, .value = "embed,3" },
        .{ .id = .stub, .contents = "ELF" },       .{ .id = .@"export", .value = "f,NONAME" },
    }) |setting| try testing.expectError(error.InvalidOption, apply(arena, &o, setting));
}
