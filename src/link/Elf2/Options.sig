//! What `Elf2` does with the options of a link that need more than a look at `link.File.OpenOptions`.
//! `check` refuses what would give another program than the one that was asked for, and warns about
//! options that only make the file smaller or faster to load.

/// `--wrap`: what an undefined symbol means instead.
wrap: std.array_hash_map.String([]const u8) = .empty,
version_script: ?VersionScript = null,
/// `-Bsymbolic`: references to our own definitions stay with them.
bind_locally: bool = false,
/// `-u`: archive members that define one of these are part of the link. Owned by `Compilation`.
wanted: []const []const u8 = &.{},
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
    if (options.linker_script != null) return diags.fail("this linker does not support linker scripts{s}", .{hint(comp)});
    if (options.nmagic) return diags.fail("this linker does not support --nmagic{s}", .{hint(comp)});
    if (options.print_map) return diags.fail("this linker does not support --print-map{s}", .{hint(comp)});
    if (options.emit_relocs and kind != .REL) return diags.fail("this linker does not support --emit-relocs{s}", .{hint(comp)});
    if (options.compress_debug_sections != .none and kind != .REL)
        return diags.fail("this linker does not support --compress-debug-sections={t}{s}", .{ options.compress_debug_sections, hint(comp) });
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
        try warn(options, diags, "'-z norelro' has no effect on a file that is updated incrementally");
    if (options.build_id != .none and (comp.getTarget().cpu.arch.isBpf() or comp.getTarget().cpu.arch == .avr))
        return diags.fail("--build-id is not supported for {t}", .{comp.getTarget().cpu.arch});
    // `--sort-section` is about the wildcards of linker scripts, and all programs export what they
    // define, as with `--export-dynamic`: neither needs a word.
    if (options.gc_sections == true or options.print_gc_sections)
        try warn(options, diags, "--gc-sections has no effect: this linker keeps all sections of the objects it uses");
    if (options.print_icf_sections)
        try warn(options, diags, "--print-icf-sections has no effect: this linker does not fold identical sections");
    if (options.hash_style == .gnu)
        try warn(options, diags, "--hash-style=gnu has no effect: this linker writes the table '.hash', which all loaders accept");
    if (options.allow_shlib_undefined == false)
        try warn(options, diags, "--no-allow-shlib-undefined has no effect: this linker does not check the symbols that shared libraries need");
}

fn warn(options: *const link.File.OpenOptions, diags: *link.Diags, comptime message: []const u8) error{AlreadyReported}!void {
    if (options.fatal_warnings) return diags.fail(message, .{});
    log.warn(message, .{});
}

/// Where another linker can help.
fn hint(comp: *Compilation) []const u8 {
    return switch (comp.getTarget().cpu.arch) {
        .x86_64, .aarch64, .aarch64_be, .riscv32, .riscv64, .x86, .arm, .thumb => ", try -fno-new-linker",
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
const log = std.log.scoped(.link);

const Compilation = @import("../../Compilation.sig");
const VersionScript = @import("../Elf/VersionScript.sig");
const link = @import("../../link.sig");
