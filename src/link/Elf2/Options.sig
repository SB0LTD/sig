//! What `Elf2` does with the options of a link that need more than a look at `link.File.OpenOptions`.
//! `check` refuses what this linker cannot do: nothing is ignored without a word.

/// `--wrap`: what an undefined symbol means instead.
wrap: std.array_hash_map.String([]const u8) = .empty,
version_script: ?VersionScript = null,
/// `-Bsymbolic`: references to our own definitions stay with them.
bind_locally: bool = false,
/// `-u`: archive members that define one of these are part of the link. Owned by `Compilation`.
wanted: []const []const u8 = &.{},
/// `-T`, and before it what `--defsym` says.
script: ?Script = null,
/// The result of the last call of `resolveName`.
name_buffer: std.ArrayList(u8) = .empty,

const Options = @This();

/// Everything here lives as long as the link; `arena` owns it.
pub fn init(
    arena: Allocator,
    comp: *Compilation,
    options: *const link.File.OpenOptions,
    kind: std.elf.ET,
    default_page_size: u64,
) link.Error!Options {
    try check(comp, options, kind, default_page_size);
    var result: Options = .{ .wanted = comp.force_undefined_symbols.keys() };
    if (kind == .REL) return result;
    try result.readScript(arena, comp, options);
    for (options.symbol_wrap_set.keys()) |name| {
        try result.wrap.put(arena, name, try arena.print("__wrap_{s}", .{name}));
        try result.wrap.put(arena, try arena.print("__real_{s}", .{name}), name);
    }
    if (comp.config.link_mode != .dynamic) return result;
    result.bind_locally = options.bind_global_refs_locally and kind == .DYN and comp.config.output_mode == .Lib;
    if (options.version_script) |path| {
        const diags = &comp.link_diags;
        const source = path.root_dir.handle.readFileAlloc(comp.io, path.sub_path, arena, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return diags.failParse(path, "cannot read the version script: {t}", .{e}),
        };
        var failure: VersionScript.Failure = .{};
        result.version_script = VersionScript.parse(arena, source, &failure) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidVersionScript => return diags.failParse(path, "version script line {d}: {s}", .{
                failure.line, failure.message,
            }),
        };
    }
    return result;
}

fn readScript(
    result: *Options,
    arena: Allocator,
    comp: *Compilation,
    options: *const link.File.OpenOptions,
) link.Error!void {
    const diags = &comp.link_diags;
    if (options.linker_script == null and options.defsyms.len == 0) return;
    var defsyms: std.ArrayList(u8) = .empty;
    for (options.defsyms) |definition| {
        const equals = std.mem.findScalar(u8, definition, '=').?;
        try defsyms.print(arena, "{s} = {s};\n", .{ definition[0..equals], definition[equals + 1 ..] });
    }
    const path: std.Build.Cache.Path = options.linker_script orelse .initCwd("command line");
    const script_source: []const u8 = if (options.linker_script != null)
        path.root_dir.handle.readFileAlloc(comp.io, path.sub_path, arena, ScriptFiles.max_size) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return diags.failParse(path, "cannot read the linker script: {t}", .{e}),
        }
    else
        "";
    // On the same line, so that the lines of the script keep their numbers.
    const source = if (defsyms.items.len != 0)
        try std.mem.concat(arena, u8, &.{ "INCLUDE \"--defsym\" ", script_source })
    else
        script_source;
    var failure: Script.Failure = .{};
    var files: ScriptFiles = .{ .io = comp.io, .path = path, .defsyms = defsyms.items };
    const script = Script.parse(arena, source, files.includes(), &failure) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidScript => return diags.failParse(path, "{s}{s}line {d}: {s}{s}{s}", .{
            failure.file orelse "",
            if (failure.file != null) ", " else "",
            failure.line,
            failure.message,
            if (failure.subject.len != 0) ": " else "",
            failure.subject,
        }),
    };
    result.script = script;
    if (script.has_headers and !script.has_sections) return diags.failParse(path, "PHDRS needs SECTIONS", .{});
    if (script.has_sections) {
        // Their addends are in the contents (32-bit), or the headers have a layout of their own.
        const arch = comp.getTarget().cpu.arch;
        if ((comp.config.link_mode == .dynamic or comp.config.pie) and (arch == .x86 or arch.isMips()))
            return diags.failParse(path, "this linker only supports SECTIONS for static programs at fixed addresses on {t}{s}", .{ arch, hint(comp) });
        if (options.emit_relocs)
            return diags.failParse(path, "this linker does not support --emit-relocs together with SECTIONS{s}", .{hint(comp)});
        if (comp.getTarget().cpu.arch.isArm())
            return diags.failParse(path, "this linker does not support SECTIONS for {t}{s}", .{ comp.getTarget().cpu.arch, hint(comp) });
    }

    // What the script uses has to be found and to stay.
    var assigned: std.array_hash_map.String(void) = .empty;
    for (script.commands) |command| switch (command) {
        .assignment => |a| try assigned.put(arena, a.name, {}),
        .assertion => {},
        .section => |section| for (section.statements) |statement| switch (statement) {
            .assignment => |a| try assigned.put(arena, a.name, {}),
            else => {},
        },
    };
    var wanted: std.ArrayList([]const u8) = .empty;
    try wanted.appendSlice(arena, result.wanted);
    try wanted.appendSlice(arena, script.externs);
    for (try ScriptLayout.referencedNames(arena, &script)) |name| {
        if (!assigned.contains(name)) try wanted.append(arena, name);
    }
    result.wanted = wanted.items;
}

/// Whether the layout comes from the linker script.
pub fn placesSections(options: *const Options) bool {
    return if (options.script) |*script| script.has_sections else false;
}

/// `KEEP`
pub fn keeps(options: *const Options, file: Script.InputFile, name: []const u8) bool {
    const script = if (options.script) |*script| script else return false;
    const match = script.findInput(file, name) orelse return false;
    return script.commands[match.command].section.statements[match.statement].input.keep;
}

pub fn deinit(options: *Options, gpa: Allocator) void {
    options.name_buffer.deinit(gpa);
}

fn check(
    comp: *Compilation,
    options: *const link.File.OpenOptions,
    kind: std.elf.ET,
    default_page_size: u64,
) error{AlreadyReported}!void {
    const diags = &comp.link_diags;
    switch (comp.getTarget().cpu.arch) {
        .riscv32be, .riscv64be => |arch| return diags.fail("no linker supports {t}", .{arch}),
        // Their relocations are not written as the objects have them.
        .riscv32, .riscv64, .loongarch32, .loongarch64 => |arch| if (options.emit_relocs and kind != .REL)
            return diags.fail("--emit-relocs is not supported for {t}{s}", .{ arch, hint(comp) }),
        else => {},
    }
    if (options.linker_script != null or options.defsyms.len != 0) {
        const name = if (options.linker_script != null) "a linker script" else "--defsym";
        if (kind == .REL) return diags.fail("{s} is only for programs and shared libraries", .{name});
        if (comp.config.incremental) return diags.fail("{s} is for a finished file, not for one that is updated incrementally", .{name});
        if (comp.getTarget().cpu.arch.isBpf() or comp.getTarget().cpu.arch == .avr)
            return diags.fail("{s} is not supported for {t}", .{ name, comp.getTarget().cpu.arch });
    }
    const finished_only: ?[]const u8 = if (options.nmagic)
        "--nmagic"
    else if (options.print_map)
        "--print-map"
    else if (options.emit_relocs)
        "--emit-relocs"
    else if (options.compress_debug_sections != .none)
        "--compress-debug-sections"
    else
        null;
    if (finished_only) |name| {
        if (comp.config.incremental)
            return diags.fail("{s} is for a finished file, not for one that is updated incrementally", .{name});
        // The files for these are made in another way.
        if (kind != .REL and (comp.getTarget().cpu.arch.isBpf() or comp.getTarget().cpu.arch == .avr))
            return diags.fail("{s} is not supported for {t}", .{ name, comp.getTarget().cpu.arch });
    }
    if (options.emit_relocs and kind != .REL and comp.getTarget().cpu.arch == .mips64el)
        return diags.fail("--emit-relocs is not supported for {t}", .{comp.getTarget().cpu.arch});
    if (options.nmagic and comp.config.link_mode == .dynamic and kind != .REL)
        return diags.fail("--nmagic is for static programs: a loader needs whole pages", .{});
    if (options.build_id != .none and kind != .REL and comp.config.incremental)
        return diags.fail("--build-id is for a finished file, not for one that is updated incrementally", .{});
    if (options.z_max_page_size) |size| {
        if (!std.math.isPowerOfTwo(size) or size < 0x1000 or size > 1 << 30)
            return diags.fail("-z max-page-size={d}: the value is not a power of two from 4 KiB to 1 GiB", .{size});
    }
    if (options.image_base) |base| {
        const page_size = options.z_max_page_size orelse default_page_size;
        if (base % page_size != 0)
            return diags.fail("--image-base=0x{x} is not a multiple of the page size 0x{x}", .{ base, page_size });
        if (comp.getTarget().ptrBitWidth() <= 32 and base > std.math.maxInt(u32))
            return diags.fail("--image-base=0x{x} is outside of the address space", .{base});
    }
    if (kind == .REL) return;
    if (!options.z_relro and comp.config.incremental)
        return diags.fail("'-z norelro' is for a finished file, not for one that is updated incrementally", .{});
    if (options.build_id != .none and (comp.getTarget().cpu.arch.isBpf() or comp.getTarget().cpu.arch == .avr))
        return diags.fail("--build-id is not supported for {t}", .{comp.getTarget().cpu.arch});
    // All programs export what they define, as with `--export-dynamic`: that needs no word.
    if (options.gc_sections == true and comp.config.incremental)
        return diags.fail("--gc-sections is for a finished file, not for one that is updated incrementally", .{});
    if (options.hash_style == .gnu) {
        if (comp.config.incremental)
            return diags.fail("--hash-style=gnu is for a finished file, not for one that is updated incrementally", .{});
        // Their loaders want the symbols in the order of the GOT as well, and have another table.
        if (comp.getTarget().cpu.arch.isMips())
            return diags.fail("--hash-style=gnu is not possible for {t}; use --hash-style=sysv", .{comp.getTarget().cpu.arch});
    }
}

/// Where another linker can help.
fn hint(comp: *Compilation) []const u8 {
    return switch (comp.getTarget().cpu.arch) {
        .x86_64, .aarch64, .aarch64be, .riscv32, .riscv64, .x86, .arm, .thumb => ", try -fno-new-linker",
        else => "",
    };
}

pub const Name = struct {
    name: []const u8,
    /// Not more visible than this.
    visibility: std.elf.STV = .DEFAULT,
};

/// The name and visibility that a symbol of an input gets by the options. The result is valid until
/// the next call. Giving the result to this function again changes nothing.
pub fn resolveName(options: *Options, gpa: Allocator, name: []const u8, defined: bool, visibility: std.elf.STV) Allocator.Error!Name {
    if (!defined) return .{ .name = options.wrap.get(name) orelse name };
    switch (visibility) {
        .DEFAULT, .PROTECTED => {},
        .HIDDEN, .INTERNAL => return .{ .name = name },
    }
    const bound: std.elf.STV = if (options.bind_locally) .PROTECTED else .DEFAULT;
    const script = if (options.version_script) |*parsed| parsed else return .{ .name = name, .visibility = bound };
    if (std.mem.findScalar(u8, name, '@') != null) return .{ .name = name, .visibility = bound };
    const index = script.find(name) orelse return .{ .name = name, .visibility = bound };
    if (index == VersionScript.local_index) return .{ .name = name, .visibility = .HIDDEN };
    if (index == VersionScript.global_index) return .{ .name = name, .visibility = bound };
    options.name_buffer.clearRetainingCapacity();
    try options.name_buffer.print(gpa, "{s}@@{s}", .{ name, script.versions.items[index - VersionScript.first_version_index].name });
    return .{ .name = options.name_buffer.items, .visibility = bound };
}

/// `--no-undefined-version`
pub fn checkUnused(options: *const Options, comp: *Compilation) error{AlreadyReported}!void {
    const script = options.version_script orelse return;
    var failed = false;
    for (script.exact.keys(), script.exact.values()) |name, entry| {
        if (entry.used) continue;
        failed = true;
        comp.link_diags.addError("version script names symbol '{s}', which is not defined", .{name});
    }
    if (failed) return error.AlreadyReported;
}

test resolveName {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: VersionScript.Failure = .{};
    var options: Options = .{
        .version_script = try VersionScript.parse(arena, "V1 { global: foo; local: *; };", &failure),
    };
    defer options.deinit(gpa);
    try options.wrap.put(arena, "malloc", "__wrap_malloc");
    try options.wrap.put(arena, "__real_malloc", "malloc");

    try std.testing.expectEqualStrings("__wrap_malloc", (try options.resolveName(gpa, "malloc", false, .DEFAULT)).name);
    try std.testing.expectEqualStrings("malloc", (try options.resolveName(gpa, "__real_malloc", false, .DEFAULT)).name);
    const foo = try options.resolveName(gpa, "foo", true, .DEFAULT);
    try std.testing.expectEqualStrings("foo@@V1", foo.name);
    try std.testing.expectEqualStrings("foo@@V1", (try options.resolveName(gpa, foo.name, true, .DEFAULT)).name);
    const bar = try options.resolveName(gpa, "bar", true, .DEFAULT);
    try std.testing.expectEqualStrings("bar", bar.name);
    try std.testing.expectEqual(std.elf.STV.HIDDEN, bar.visibility);
    try std.testing.expectEqualStrings("foo", (try options.resolveName(gpa, "foo", true, .HIDDEN)).name);
}

const std = @import("std");
const Allocator = std.mem.Allocator;

const Compilation = @import("../../Compilation.sig");
const Script = @import("../Elf/Script.sig");
const ScriptFiles = @import("../Elf/ScriptFiles.sig");
const ScriptLayout = @import("ScriptLayout.sig");
const VersionScript = @import("../Elf/VersionScript.sig");
const link = @import("../../link.sig");
