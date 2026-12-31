//! Linker options that the batch passes of `Elf` need besides the ones that live directly in `Elf`.
//! They are copied once from `link.File.OpenOptions`; every option is either honoured by a pass or
//! refused with a clear error in `check`.

hash_style: HashStyle = .both,
/// Only sorts what the wildcards of a linker script select.
sort_section: ?SortSection = null,
/// Put the read-only sections into the executable segment (`--no-rosegment`), together with the
/// ELF header and the program headers.
no_rosegment: bool = false,
/// Emit `PT_GNU_RELRO` (`-z relro`).
relro: bool = false,
/// `-z common-page-size`: the page size at which the read-only-after-relocation part ends.
common_page_size: u64 = 0x1000,
emit_relocs: bool = false,
nmagic: bool = false,
/// This linker has no warnings: what it does not accept is an error.
fatal_warnings: bool = false,
/// `-Bsymbolic`
bind_globals_locally: bool = false,
/// `--enable-new-dtags`: `DT_RUNPATH` when true, `DT_RPATH` when false.
new_dtags: bool = true,
allow_undefined_version: bool = false,
print_map: bool = false,
print_icf_sections: bool = false,
compress_debug_sections: std.sig.CompressDebugSections = .none,
linker_script: ?Path = null,
/// `--defsym` as the text of a linker script.
defsyms: []const u8 = "",
/// Where a linker script with `SECTIONS` starts: at zero unless `--image-base` says something else.
script_base: u64 = 0,
version_script: ?Path = null,
/// `-u` symbols. Owned by `Compilation`.
undefined_symbols: []const []const u8 = &.{},
/// `--wrap` symbols. Owned by the caller of `link.File.open`.
wrap: []const []const u8 = &.{},
/// True when the program asked for an entry point by name (or for the default one), false when the
/// linker script may choose it.
explicit_entry: bool = false,
/// Problems found while the options were copied, reported by `check`.
bad_max_page_size: ?u64 = null,
bad_common_page_size: ?u64 = null,

const Options = @This();

pub const HashStyle = enum { sysv, gnu, both };
pub const SortSection = enum { name, alignment };

pub fn init(arena: Allocator, comp: *Compilation, options: link.File.OpenOptions) Allocator.Error!Options {
    const target = &comp.root_mod.resolved_target.result;
    // The dynamic linker of NetBSD accepts exactly two `PT_LOAD` segments per file, and no
    // `PT_GNU_RELRO`: https://github.com/ziglang/zig/issues/9109
    const netbsd_layout = target.os.tag == .netbsd and switch (comp.config.output_mode) {
        .Exe => true,
        .Lib => comp.config.link_mode == .dynamic,
        .Obj => false,
    };
    var defsyms: std.ArrayList(u8) = .empty;
    for (options.defsyms) |definition| {
        const equals = std.mem.findScalar(u8, definition, '=').?;
        try defsyms.print(arena, "{s} = {s};\n", .{ definition[0..equals], definition[equals + 1 ..] });
    }
    return .{
        .hash_style = options.hash_style,
        .sort_section = options.sort_section,
        .no_rosegment = netbsd_layout,
        .relro = options.z_relro and !netbsd_layout,
        .common_page_size = if (isPageSize(options.z_common_page_size)) options.z_common_page_size.? else 0x1000,
        .emit_relocs = options.emit_relocs,
        .nmagic = options.nmagic,
        .fatal_warnings = options.fatal_warnings,
        .bind_globals_locally = options.bind_global_refs_locally,
        .new_dtags = options.enable_new_dtags orelse true,
        .allow_undefined_version = options.allow_undefined_version,
        .print_map = options.print_map,
        .print_icf_sections = options.print_icf_sections,
        .compress_debug_sections = options.compress_debug_sections,
        .linker_script = options.linker_script,
        .defsyms = defsyms.items,
        .script_base = options.image_base orelse 0,
        .version_script = options.version_script,
        .undefined_symbols = comp.force_undefined_symbols.keys(),
        .wrap = try arena.dupe([]const u8, options.symbol_wrap_set.keys()),
        .explicit_entry = options.entry == .named or options.entry == .enabled,
        .bad_max_page_size = if (options.z_max_page_size != null and !isPageSize(options.z_max_page_size))
            options.z_max_page_size
        else
            null,
        .bad_common_page_size = if (options.z_common_page_size != null and !isPageSize(options.z_common_page_size))
            options.z_common_page_size
        else
            null,
    };
}

fn isPageSize(opt: ?u64) bool {
    const size = opt orelse return false;
    return size != 0 and math.isPowerOfTwo(size) and size <= 1 << 30;
}

/// The page size that segments are aligned to: `-z max-page-size` if it is usable, else the default
/// of the processor.
pub fn maxPageSize(options: link.File.OpenOptions, default: u32) u32 {
    if (options.nmagic) return 1;
    if (!isPageSize(options.z_max_page_size)) return default;
    return @intCast(options.z_max_page_size.?);
}

/// Reports every option combination that would give a wrong file.
pub fn check(options: *const Options, elf_file: *Elf) error{AlreadyReported}!void {
    const comp = elf_file.base.comp;
    const diags = &comp.link_diags;
    if (options.bad_max_page_size) |size|
        return diags.fail("-z max-page-size={d}: the value is not a power of two up to 1 GiB", .{size});
    if (options.compress_debug_sections == .zstd)
        return diags.fail("--compress-debug-sections=zstd is not supported by this linker, use zlib", .{});
    if (options.bad_common_page_size) |size|
        return diags.fail("-z common-page-size={d}: the value is not a power of two up to 1 GiB", .{size});
    if (elf_file.base.isObject() and options.linker_script != null)
        return diags.fail("a linker script cannot be applied to object file output", .{});
    if (elf_file.base.isObject() and options.defsyms.len != 0)
        return diags.fail("--defsym cannot be applied to object file output", .{});
    if (elf_file.base.isRelocatable()) return;
    if (options.nmagic and comp.config.link_mode == .dynamic)
        return diags.fail("--nmagic needs a static link: a dynamic linker cannot map segments that share a page", .{});
}

test isPageSize {
    try std.testing.expect(isPageSize(0x1000));
    try std.testing.expect(isPageSize(1));
    try std.testing.expect(!isPageSize(0));
    try std.testing.expect(!isPageSize(0x1001));
    try std.testing.expect(!isPageSize(1 << 40));
    try std.testing.expect(!isPageSize(null));
}

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;

const Compilation = @import("../../Compilation.sig");
const Elf = @import("../Elf.sig");
const link = @import("../../link.sig");
