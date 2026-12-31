//! Options of the command line that only some linkers have. Each linker says which ones it does; the
//! others are an error if the output would be another one than asked for, and a warning if not.

/// Those that are not in every linker. Only what differs from the default counts as given.
pub const Supported = struct {
    print_map: bool = false,
    soname: bool = false,
    image_base: bool = false,
    build_id_bytes: bool = false,
    darwin: bool = false,
};

/// The first option that was given and that the output cannot do without, to be reported in `flush`,
/// where linkers can report errors. Warns about the ones that can be left out.
pub fn check(options: *const link.File.OpenOptions, supported: Supported) ?[]const u8 {
    if (harmless(options, supported)) |name| log.warn("ignoring the linker option {s}, which this linker does not have", .{name});
    return required(options, supported);
}

fn required(options: *const link.File.OpenOptions, supported: Supported) ?[]const u8 {
    if (options.linker_script != null) return "--script";
    if (options.version_script != null) return "--version-script";
    if (options.symbol_wrap_set.entries.len != 0) return "--wrap";
    if (options.defsyms.len != 0) return "--defsym";
    if (options.emit_relocs) return "--emit-relocs";
    if (options.compress_debug_sections != .none) return "--compress-debug-sections";
    if (options.sort_section != null) return "--sort-section";
    if (options.print_icf_sections) return "--print-icf-sections";
    if (options.print_map and !supported.print_map) return "--print-map";
    if (options.soname != null and !supported.soname) return "-soname";
    if (options.image_base != null and !supported.image_base) return "--image-base";
    if (options.module_definition_file != null) return "a module definition file";
    if (!supported.build_id_bytes) switch (options.build_id) {
        .hexstring => return "--build-id=0x...",
        else => {},
    };
    if (!supported.darwin) {
        if (options.install_name != null) return "-install_name";
        if (options.entitlements != null) return "--entitlements";
        if (options.pagezero_size != null) return "-pagezero_size";
        if (options.darwin.sections.items.len != 0) return "-sectcreate";
        if (options.darwin.aliases.items.len != 0) return "-alias";
        if (options.darwin.order.items.len != 0) return "-order_file";
        if (options.darwin.restrictsExports()) return "a list of exported symbols";
        if (options.darwin.bundle) return "-bundle";
        if (options.darwin.map != null) return "-map";
    }
    return null;
}

/// These only change how the file is loaded or laid out, or what the linker says about it.
fn harmless(options: *const link.File.OpenOptions, supported: Supported) ?[]const u8 {
    if (options.z_nodelete) return "-z nodelete";
    if (options.z_notext) return "-z notext";
    if (options.z_origin) return "-z origin";
    if (options.z_nocopyreloc) return "-z nocopyreloc";
    if (options.z_common_page_size != null) return "-z common-page-size";
    if (options.z_max_page_size != null) return "-z max-page-size";
    if (options.nmagic) return "--nmagic";
    if (options.fatal_warnings) return "--fatal-warnings";
    if (!supported.darwin) {
        if (options.headerpad_size != null) return "-headerpad";
        if (options.headerpad_max_install_names) return "-headerpad_max_install_names";
        if (options.dead_strip_dylibs) return "-dead_strip_dylibs";
        if (options.force_load_objc) return "-ObjC";
    }
    return null;
}

const std = @import("std");
const link = @import("../link.sig");
const log = std.log.scoped(.link);
