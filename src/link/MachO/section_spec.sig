//! The section specifiers of `linksection` for Mach-O: "segment,section[,type[,attributes]]", the
//! same as in the `.section` directive of assemblers. Attributes are separated by '+'.

const std = @import("std");
const macho = std.macho;
const mem = std.mem;
const testing = std.testing;

pub const SectionSpec = struct {
    segname: []const u8,
    sectname: []const u8,
    /// Type and attributes.
    flags: u32,
};

pub const Error = error{
    /// Not of the form "segment,section[,type[,attributes]]".
    InvalidSectionSpec,
    /// The linker makes sections of this type itself, or they have no contents.
    UnsupportedSectionType,
};

pub fn parse(text: []const u8) Error!SectionSpec {
    var it = mem.splitScalar(u8, text, ',');
    const segname = mem.trim(u8, it.first(), " ");
    const sectname = mem.trim(u8, it.next() orelse return error.InvalidSectionSpec, " ");
    if (segname.len == 0 or segname.len > 16) return error.InvalidSectionSpec;
    if (sectname.len == 0 or sectname.len > 16) return error.InvalidSectionSpec;

    var flags: u32 = if (it.next()) |type_name|
        try parseType(mem.trim(u8, type_name, " "))
    else
        defaultType(sectname);

    if (it.next()) |attributes| {
        var attr_it = mem.splitScalar(u8, attributes, '+');
        while (attr_it.next()) |attribute| flags |= try parseAttribute(mem.trim(u8, attribute, " "));
    }
    // What would follow is the size of the entries of `symbol_stubs`.
    if (it.next() != null) return error.InvalidSectionSpec;

    return .{ .segname = segname, .sectname = sectname, .flags = flags };
}

/// These sections have their type by name when the specifier has none.
fn defaultType(sectname: []const u8) u32 {
    if (mem.eql(u8, sectname, "__mod_init_func")) return macho.S_MOD_INIT_FUNC_POINTERS;
    if (mem.eql(u8, sectname, "__mod_term_func")) return macho.S_MOD_TERM_FUNC_POINTERS;
    if (mem.eql(u8, sectname, "__interpose")) return macho.S_INTERPOSING;
    return macho.S_REGULAR;
}

fn parseType(name: []const u8) Error!u32 {
    const types = [_]struct { []const u8, u32 }{
        .{ "regular", macho.S_REGULAR },
        .{ "cstring_literals", macho.S_CSTRING_LITERALS },
        .{ "4byte_literals", macho.S_4BYTE_LITERALS },
        .{ "8byte_literals", macho.S_8BYTE_LITERALS },
        .{ "16byte_literals", macho.S_16BYTE_LITERALS },
        .{ "literal_pointers", macho.S_LITERAL_POINTERS },
        .{ "mod_init_funcs", macho.S_MOD_INIT_FUNC_POINTERS },
        .{ "mod_term_funcs", macho.S_MOD_TERM_FUNC_POINTERS },
        .{ "coalesced", macho.S_COALESCED },
        .{ "interposing", macho.S_INTERPOSING },
    };
    for (types) |entry| {
        if (mem.eql(u8, name, entry[0])) return entry[1];
    }
    const unsupported = [_][]const u8{
        "zerofill",
        "gb_zerofill",
        "symbol_stubs",
        "lazy_symbol_pointers",
        "non_lazy_symbol_pointers",
        "thread_local_regular",
        "thread_local_zerofill",
        "thread_local_variables",
        "thread_local_variable_pointers",
        "thread_local_init_function_pointers",
    };
    for (unsupported) |other| {
        if (mem.eql(u8, name, other)) return error.UnsupportedSectionType;
    }
    return error.InvalidSectionSpec;
}

fn parseAttribute(name: []const u8) Error!u32 {
    const attributes = [_]struct { []const u8, u32 }{
        .{ "none", 0 },
        .{ "pure_instructions", macho.S_ATTR_PURE_INSTRUCTIONS },
        .{ "no_toc", macho.S_ATTR_NO_TOC },
        .{ "strip_static_syms", macho.S_ATTR_STRIP_STATIC_SYMS },
        .{ "no_dead_strip", macho.S_ATTR_NO_DEAD_STRIP },
        .{ "live_support", macho.S_ATTR_LIVE_SUPPORT },
        .{ "self_modifying_code", macho.S_ATTR_SELF_MODIFYING_CODE },
        .{ "debug", macho.S_ATTR_DEBUG },
    };
    for (attributes) |entry| {
        if (mem.eql(u8, name, entry[0])) return entry[1];
    }
    return error.InvalidSectionSpec;
}

test "section specifier - names" {
    const spec = try parse("__DATA,__custom");
    try testing.expectEqualStrings("__DATA", spec.segname);
    try testing.expectEqualStrings("__custom", spec.sectname);
    try testing.expectEqual(@as(u32, macho.S_REGULAR), spec.flags);
}

test "section specifier - type and attributes" {
    try testing.expectEqual(
        @as(u32, macho.S_MOD_INIT_FUNC_POINTERS),
        (try parse("__DATA,__mod_init_func")).flags,
    );
    try testing.expectEqual(
        @as(u32, macho.S_MOD_INIT_FUNC_POINTERS),
        (try parse("__DATA, __init, mod_init_funcs")).flags,
    );
    try testing.expectEqual(
        @as(u32, macho.S_REGULAR | macho.S_ATTR_NO_DEAD_STRIP | macho.S_ATTR_LIVE_SUPPORT),
        (try parse("__DATA,__keep,regular,no_dead_strip+live_support")).flags,
    );
}

test "section specifier - errors" {
    try testing.expectError(error.InvalidSectionSpec, parse(".data"));
    try testing.expectError(error.InvalidSectionSpec, parse("__DATA,"));
    try testing.expectError(error.InvalidSectionSpec, parse(",__data"));
    try testing.expectError(error.InvalidSectionSpec, parse("__DATA,__a_name_of_more_than_16"));
    try testing.expectError(error.InvalidSectionSpec, parse("__DATA,__a,unknown"));
    try testing.expectError(error.InvalidSectionSpec, parse("__DATA,__a,regular,unknown"));
    try testing.expectError(error.InvalidSectionSpec, parse("__DATA,__a,regular,none,16"));
    try testing.expectError(error.UnsupportedSectionType, parse("__DATA,__a,zerofill"));
    try testing.expectError(error.UnsupportedSectionType, parse("__DATA,__a,thread_local_regular"));
}
