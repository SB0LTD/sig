const Object = @This();

const Wasm = @import("../Wasm.sig");
const Alignment = Wasm.Alignment;

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;
const log = std.log.scoped(.object);
const assert = std.safety.assert;

/// Wasm spec version used for this `Object`
version: u32,
/// For error reporting purposes only.
/// Name (read path) of the object or archive file.
path: Path,
/// For error reporting purposes only.
/// If this represents an object in an archive, it's the basename of the
/// object, and path refers to the archive.
archive_member_name: Wasm.OptionalString,
/// Represents the function ID that must be called on startup.
/// This is `null` by default as runtimes may determine the startup
/// function themselves. This is essentially legacy.
start_function: Wasm.OptionalObjectFunctionIndex,
/// A slice of features that tell the linker what features are mandatory, used
/// (or therefore missing) and must generate an error when another object uses
/// features that are not supported by the other.
features: Wasm.Feature.Set,
/// Points into `Wasm.object_functions`
functions: RelativeSlice,
/// Points into `Wasm.object_function_imports`
function_imports: RelativeSlice,
/// Points into `Wasm.object_global_imports`
global_imports: RelativeSlice,
/// Points into `Wasm.object_table_imports`
table_imports: RelativeSlice,
// Points into `Wasm.object_data_imports`
data_imports: RelativeSlice,
/// Points into Wasm object_custom_segments
custom_segments: RelativeSlice,
/// Points into Wasm object_init_funcs
init_funcs: RelativeSlice,
/// Points into Wasm object_comdats
comdats: RelativeSlice,
/// Guaranteed to be non-null when functions has nonzero length.
code_section_index: ?Wasm.ObjectSectionIndex,
/// Guaranteed to be non-null when globals has nonzero length.
global_section_index: ?Wasm.ObjectSectionIndex,
/// Guaranteed to be non-null when data segments has nonzero length.
data_section_index: ?Wasm.ObjectSectionIndex,
is_included: bool,

pub const RelativeSlice = struct {
    off: u32,
    len: u32,
};

pub const Inclusion = enum {
    /// Everything in the object becomes part of the output (`--whole-archive`).
    must_link,
    /// The object was given by itself, or something needed it: a member of an archive that defines
    /// a missing symbol. What it asks to keep is kept.
    needed,
    /// A member of an archive which nothing needs so far. Its definitions stand behind all others.
    available,
};

pub const SegmentInfo = struct {
    name: Wasm.String,
    flags: Flags,

    /// Matches the ABI.
    pub const Flags = bitpack struct(u32) {
        /// Signals that the segment contains only null terminated strings allowing
        /// the linker to perform merging.
        strings: bool,
        /// The segment contains thread-local data. This means that a unique copy
        /// of this segment will be created for each thread.
        tls: bool,
        /// If the object file is included in the final link, the segment should be
        /// retained in the final output regardless of whether it is used by the
        /// program.
        retain: bool,
        alignment: Alignment,

        _: u23 = 0,
    };
};

pub const FunctionImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    function_index: ScratchSpace.FuncTypeIndex,
};

pub const GlobalImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    valtype: std.wasm.Valtype,
    mutable: bool,
};

pub const TableImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    limits_min: u32,
    limits_max: u32,
    limits_has_max: bool,
    limits_is_shared: bool,
    ref_type: std.wasm.RefType,
};

pub const TagImport = struct {
    module_name: Wasm.String,
    name: Wasm.String,
    type_index: ScratchSpace.FuncTypeIndex,
};

pub const DataSegmentFlags = enum(u32) { active, passive, active_memidx };

pub const SubsectionType = enum(u8) {
    segment_info = 5,
    init_funcs = 6,
    comdat_info = 7,
    symbol_table = 8,
};

/// Specified by https://github.com/WebAssembly/tool-conventions/blob/main/Linking.md
pub const RelocationType = enum(u8) {
    function_index_leb = 0,
    table_index_sleb = 1,
    table_index_i32 = 2,
    memory_addr_leb = 3,
    memory_addr_sleb = 4,
    memory_addr_i32 = 5,
    type_index_leb = 6,
    global_index_leb = 7,
    function_offset_i32 = 8,
    section_offset_i32 = 9,
    event_index_leb = 10,
    memory_addr_rel_sleb = 11,
    table_index_rel_sleb = 12,
    global_index_i32 = 13,
    memory_addr_leb64 = 14,
    memory_addr_sleb64 = 15,
    memory_addr_i64 = 16,
    memory_addr_rel_sleb64 = 17,
    table_index_sleb64 = 18,
    table_index_i64 = 19,
    table_number_leb = 20,
    memory_addr_tls_sleb = 21,
    function_offset_i64 = 22,
    memory_addr_locrel_i32 = 23,
    table_index_rel_sleb64 = 24,
    memory_addr_tls_sleb64 = 25,
    function_index_i32 = 26,
};

pub const Symbol = struct {
    flags: Wasm.SymbolFlags,
    name: Wasm.OptionalString,
    pointee: Pointee,

    /// https://github.com/WebAssembly/tool-conventions/blob/df8d737539eb8a8f446ba5eab9dc670c40dfb81e/Linking.md#symbol-table-subsection
    pub const Tag = enum(u8) {
        function,
        data,
        global,
        section,
        event,
        table,
    };

    const Pointee = union(enum) {
        function: Wasm.ObjectFunctionIndex,
        function_import: ScratchSpace.FuncImportIndex,
        data: Wasm.ObjectData.Index,
        data_import: void,
        global: Wasm.ObjectGlobalIndex,
        global_import: ScratchSpace.GlobalImportIndex,
        section: Wasm.ObjectSectionIndex,
        table: Wasm.ObjectTableIndex,
        table_import: ScratchSpace.TableImportIndex,
        tag: Wasm.ObjectTagIndex,
        tag_import: ScratchSpace.TagImportIndex,
    };
};

pub const ScratchSpace = struct {
    func_types: std.ArrayList(Wasm.FunctionType.Index) = .empty,
    func_type_indexes: std.ArrayList(FuncTypeIndex) = .empty,
    func_imports: std.ArrayList(FunctionImport) = .empty,
    global_imports: std.ArrayList(GlobalImport) = .empty,
    table_imports: std.ArrayList(TableImport) = .empty,
    tag_imports: std.ArrayList(TagImport) = .empty,
    symbol_table: std.ArrayList(Symbol) = .empty,
    segment_info: std.ArrayList(SegmentInfo) = .empty,
    exports: std.ArrayList(Export) = .empty,

    const Export = struct {
        name: Wasm.String,
        pointee: Pointee,

        const Pointee = union(std.wasm.ExternalKind) {
            function: Wasm.ObjectFunctionIndex,
            table: Wasm.ObjectTableIndex,
            memory: Wasm.ObjectMemory.Index,
            global: Wasm.ObjectGlobalIndex,
            tag: Wasm.ObjectTagIndex,
        };
    };

    /// Index into `func_imports`.
    const FuncImportIndex = enum(u32) {
        _,

        fn ptr(index: FuncImportIndex, ss: *const ScratchSpace) *FunctionImport {
            return &ss.func_imports.items[@backingInt(index)];
        }
    };

    /// Index into `global_imports`.
    const GlobalImportIndex = enum(u32) {
        _,

        fn ptr(index: GlobalImportIndex, ss: *const ScratchSpace) *GlobalImport {
            return &ss.global_imports.items[@backingInt(index)];
        }
    };

    /// Index into `table_imports`.
    const TableImportIndex = enum(u32) {
        _,

        fn ptr(index: TableImportIndex, ss: *const ScratchSpace) *TableImport {
            return &ss.table_imports.items[@backingInt(index)];
        }
    };

    /// Index into `tag_imports`.
    const TagImportIndex = enum(u32) {
        _,

        fn ptr(index: TagImportIndex, ss: *const ScratchSpace) *TagImport {
            return &ss.tag_imports.items[@backingInt(index)];
        }
    };

    /// Index into `func_types`.
    const FuncTypeIndex = enum(u32) {
        _,

        fn ptr(index: FuncTypeIndex, ss: *const ScratchSpace) *Wasm.FunctionType.Index {
            return &ss.func_types.items[@backingInt(index)];
        }
    };

    pub fn deinit(ss: *ScratchSpace, gpa: Allocator) void {
        ss.exports.deinit(gpa);
        ss.func_types.deinit(gpa);
        ss.func_type_indexes.deinit(gpa);
        ss.func_imports.deinit(gpa);
        ss.global_imports.deinit(gpa);
        ss.table_imports.deinit(gpa);
        ss.tag_imports.deinit(gpa);
        ss.symbol_table.deinit(gpa);
        ss.segment_info.deinit(gpa);
        ss.* = undefined;
    }

    fn clear(ss: *ScratchSpace) void {
        ss.exports.clearRetainingCapacity();
        ss.func_types.clearRetainingCapacity();
        ss.func_type_indexes.clearRetainingCapacity();
        ss.func_imports.clearRetainingCapacity();
        ss.global_imports.clearRetainingCapacity();
        ss.table_imports.clearRetainingCapacity();
        ss.tag_imports.clearRetainingCapacity();
        ss.symbol_table.clearRetainingCapacity();
        ss.segment_info.clearRetainingCapacity();
    }
};

pub fn parse(
    wasm: *Wasm,
    bytes: []const u8,
    path: Path,
    archive_member_name: ?[]const u8,
    host_name: Wasm.OptionalString,
    ss: *ScratchSpace,
    inclusion: Inclusion,
    gc_sections: bool,
) anyerror!Object {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const is_relocatable = wasm.base.isRelocatable();
    const is64 = comp.root_mod.resolved_target.result.cpu.arch == .wasm64;

    var pos: usize = 0;

    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..std.wasm.magic.len], &std.wasm.magic)) return error.BadObjectMagic;
    pos += std.wasm.magic.len;

    const version = std.mem.readInt(u32, bytes[pos..][0..4], .little);
    pos += 4;

    const data_segment_start: u32 = @intCast(wasm.object_data_segments.items.len);
    const custom_segment_start: u32 = @intCast(wasm.object_custom_segments.entries.len);
    const functions_start: u32 = @intCast(wasm.object_functions.items.len);
    const tables_start: u32 = @intCast(wasm.object_tables.items.len);
    const tags_start: u32 = @intCast(wasm.object_tags.items.len);
    const memories_start: u32 = @intCast(wasm.object_memories.items.len);
    const globals_start: u32 = @intCast(wasm.object_globals.items.len);
    const init_funcs_start: u32 = @intCast(wasm.object_init_funcs.items.len);
    const comdats_start: u32 = @intCast(wasm.object_comdats.items.len);
    const function_imports_start: u32 = @intCast(wasm.object_function_imports.entries.len);
    const global_imports_start: u32 = @intCast(wasm.object_global_imports.entries.len);
    const table_imports_start: u32 = @intCast(wasm.object_table_imports.entries.len);
    const data_imports_start: u32 = @intCast(wasm.object_data_imports.entries.len);
    const local_section_index_base = wasm.object_total_sections;
    const object_index: Wasm.ObjectIndex = @fromBackingInt(@intCast(wasm.objects.items.len));
    const source_location: Wasm.SourceLocation = .fromObject(object_index, wasm);

    ss.clear();

    var start_function: Wasm.OptionalObjectFunctionIndex = .none;
    var opt_features: ?Wasm.Feature.Set = null;
    var saw_linking_section = false;
    var has_tls = false;
    var table_import_symbol_count: usize = 0;
    var code_section_index: ?Wasm.ObjectSectionIndex = null;
    var global_section_index: ?Wasm.ObjectSectionIndex = null;
    var data_section_index: ?Wasm.ObjectSectionIndex = null;
    while (pos < bytes.len) : (wasm.object_total_sections += 1) {
        const section_index: Wasm.ObjectSectionIndex = @fromBackingInt(@intCast(wasm.object_total_sections));

        const section_tag: std.wasm.Section = @fromBackingInt(bytes[pos]);
        pos += 1;

        const len, pos = try readLeb(u32, bytes, pos);
        const section_end = pos + len;
        if (section_end > bytes.len) return error.MalformedObject;
        switch (section_tag) {
            .custom => {
                const section_name, pos = try readBytes(bytes, pos);
                if (std.mem.eql(u8, section_name, "linking")) {
                    saw_linking_section = true;
                    const section_version, pos = try readLeb(u32, bytes, pos);
                    log.debug("link meta data version: {d}", .{section_version});
                    if (section_version != 2) return error.UnsupportedVersion;
                    while (pos < section_end) {
                        const sub_type, pos = try readEnum(SubsectionType, bytes, pos);
                        log.debug("found subsection: {t}", .{sub_type});
                        const payload_len, pos = try readLeb(u32, bytes, pos);
                        if (payload_len == 0) break;

                        const count, pos = try readLeb(u32, bytes, pos);

                        switch (sub_type) {
                            .segment_info => {
                                for (try ss.segment_info.addManyAsSlice(gpa, count)) |*segment| {
                                    const name, pos = try readBytes(bytes, pos);
                                    const alignment, pos = try readLeb(u32, bytes, pos);
                                    const flags_u32, pos = try readLeb(u32, bytes, pos);
                                    const flags: SegmentInfo.Flags = @bitCast(flags_u32);
                                    const tls = flags.tls or
                                        // Supports legacy object files that specified
                                        // being TLS by the name instead of the TLS flag.
                                        std.mem.startsWith(u8, name, ".tdata") or
                                        std.mem.startsWith(u8, name, ".tbss");
                                    has_tls = has_tls or tls;
                                    segment.* = .{
                                        .name = try wasm.internString(name),
                                        .flags = .{
                                            .strings = flags.strings,
                                            .tls = tls,
                                            .alignment = @fromBackingInt(@intCast(alignment)),
                                            .retain = flags.retain,
                                        },
                                    };
                                }
                            },
                            .init_funcs => {
                                for (try wasm.object_init_funcs.addManyAsSlice(gpa, count)) |*func| {
                                    const priority, pos = try readLeb(u32, bytes, pos);
                                    const symbol_index, pos = try readLeb(u32, bytes, pos);
                                    if (symbol_index >= ss.symbol_table.items.len)
                                        return diags.failParse(path, "init_funcs before symbol table", .{});
                                    const sym = &ss.symbol_table.items[symbol_index];
                                    if (sym.pointee != .function) {
                                        return diags.failParse(path, "init_func symbol '{s}' not a function", .{
                                            sym.name.slice(wasm) orelse "",
                                        });
                                    } else if (sym.flags.undefined) {
                                        return diags.failParse(path, "init_func symbol '{s}' is an import", .{
                                            sym.name.slice(wasm).?,
                                        });
                                    }
                                    func.* = .{
                                        .priority = priority,
                                        .function_index = sym.pointee.function,
                                    };
                                }
                            },
                            .comdat_info => {
                                for (try wasm.object_comdats.addManyAsSlice(gpa, count)) |*comdat| {
                                    const name, pos = try readBytes(bytes, pos);
                                    const flags, pos = try readLeb(u32, bytes, pos);
                                    if (flags != 0) return error.UnexpectedComdatFlags;
                                    const symbol_count, pos = try readLeb(u32, bytes, pos);
                                    const start_off: u32 = @intCast(wasm.object_comdat_symbols.len);
                                    try wasm.object_comdat_symbols.ensureUnusedCapacity(gpa, symbol_count);
                                    for (0..symbol_count) |_| {
                                        const kind, pos = try readEnum(Wasm.Comdat.Symbol.Type, bytes, pos);
                                        const index, pos = try readLeb(u32, bytes, pos);
                                        // Imports come first in each index space, and cannot be meant.
                                        const imports_len: usize, const start: u32 = switch (kind) {
                                            .data => .{ 0, data_segment_start },
                                            .function => .{ ss.func_imports.items.len, functions_start },
                                            .global => .{ ss.global_imports.items.len, globals_start },
                                            .table => .{ ss.table_imports.items.len, tables_start },
                                            .section => .{ 0, local_section_index_base },
                                            .event => .{ ss.tag_imports.items.len, tags_start },
                                        };
                                        if (index < imports_len)
                                            return diags.failParse(path, "import in COMDAT group '{s}'", .{name});
                                        wasm.object_comdat_symbols.appendAssumeCapacity(.{
                                            .kind = kind,
                                            .index = @intCast(start + (index - imports_len)),
                                        });
                                    }
                                    comdat.* = .{
                                        .name = try wasm.internString(name),
                                        .flags = flags,
                                        .symbols = .{
                                            .off = start_off,
                                            .len = @intCast(wasm.object_comdat_symbols.len - start_off),
                                        },
                                    };
                                }
                            },
                            .symbol_table => {
                                for (try ss.symbol_table.addManyAsSlice(gpa, count)) |*symbol| {
                                    const tag, pos = try readEnum(Symbol.Tag, bytes, pos);
                                    const flags, pos = try readLeb(u32, bytes, pos);
                                    symbol.* = .{
                                        .flags = @bitCast(flags),
                                        .name = .none,
                                        .pointee = undefined,
                                    };
                                    symbol.flags.initZigSpecific(
                                        inclusion != .available,
                                        // In relocatable output the flag is written, and there every
                                        // symbol that is not local is kept anyway.
                                        symbol.flags.no_strip or (!is_relocatable and
                                            (inclusion == .must_link or !gc_sections)),
                                    );

                                    switch (tag) {
                                        .data => {
                                            const name, pos = try readBytes(bytes, pos);
                                            const interned_name = try wasm.internString(name);
                                            symbol.name = interned_name.toOptional();
                                            if (symbol.flags.undefined) {
                                                symbol.pointee = .data_import;
                                            } else {
                                                const segment_index, pos = try readLeb(u32, bytes, pos);
                                                const segment_offset, pos = try readLeb(u32, bytes, pos);
                                                const size, pos = try readLeb(u32, bytes, pos);
                                                if (symbol.flags.absolute) return diags.failParse(
                                                    path,
                                                    "absolute address '{s}' is not supported",
                                                    .{name},
                                                );
                                                if (segment_index >= wasm.object_data_segments.items.len - data_segment_start)
                                                    return error.MalformedObject;
                                                try wasm.object_datas.append(gpa, .{
                                                    .segment = @fromBackingInt(@intCast(data_segment_start + segment_index)),
                                                    .offset = segment_offset,
                                                    .size = size,
                                                    .name = interned_name,
                                                    .flags = symbol.flags,
                                                });
                                                symbol.pointee = .{
                                                    .data = @fromBackingInt(@intCast(wasm.object_datas.items.len - 1)),
                                                };
                                            }
                                        },
                                        .section => {
                                            const local_section, pos = try readLeb(u32, bytes, pos);
                                            const section: Wasm.ObjectSectionIndex = @fromBackingInt(@intCast(local_section_index_base + local_section));
                                            symbol.pointee = .{ .section = section };
                                        },

                                        .function => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            try checkIndex(
                                                local_index,
                                                symbol.flags.undefined,
                                                ss.func_imports.items.len,
                                                wasm.object_functions.items.len - functions_start,
                                            );
                                            if (symbol.flags.undefined) {
                                                const function_import: ScratchSpace.FuncImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .function_import = function_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readBytes(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = function_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .function = @fromBackingInt(@intCast(functions_start + (local_index - ss.func_imports.items.len))) };
                                                const name, pos = try readBytes(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                        .global => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            try checkIndex(
                                                local_index,
                                                symbol.flags.undefined,
                                                ss.global_imports.items.len,
                                                wasm.object_globals.items.len - globals_start,
                                            );
                                            if (symbol.flags.undefined) {
                                                const global_import: ScratchSpace.GlobalImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .global_import = global_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readBytes(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = global_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .global = @fromBackingInt(@intCast(globals_start + (local_index - ss.global_imports.items.len))) };
                                                const name, pos = try readBytes(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                        .table => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            try checkIndex(
                                                local_index,
                                                symbol.flags.undefined,
                                                ss.table_imports.items.len,
                                                wasm.object_tables.items.len - tables_start,
                                            );
                                            if (symbol.flags.undefined) {
                                                table_import_symbol_count += 1;
                                                const table_import: ScratchSpace.TableImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .table_import = table_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readBytes(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = table_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .table = @fromBackingInt(@intCast(tables_start + (local_index - ss.table_imports.items.len))) };
                                                const name, pos = try readBytes(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                        .event => {
                                            const local_index, pos = try readLeb(u32, bytes, pos);
                                            try checkIndex(
                                                local_index,
                                                symbol.flags.undefined,
                                                ss.tag_imports.items.len,
                                                wasm.object_tags.items.len - tags_start,
                                            );
                                            if (symbol.flags.undefined) {
                                                const tag_import: ScratchSpace.TagImportIndex = @fromBackingInt(@intCast(local_index));
                                                symbol.pointee = .{ .tag_import = tag_import };
                                                if (symbol.flags.explicit_name) {
                                                    const name, pos = try readBytes(bytes, pos);
                                                    symbol.name = (try wasm.internString(name)).toOptional();
                                                } else {
                                                    symbol.name = tag_import.ptr(ss).name.toOptional();
                                                }
                                            } else {
                                                symbol.pointee = .{ .tag = @fromBackingInt(@intCast(tags_start + (local_index - ss.tag_imports.items.len))) };
                                                const name, pos = try readBytes(bytes, pos);
                                                symbol.name = (try wasm.internString(name)).toOptional();
                                            }
                                        },
                                    }
                                }
                            },
                        }
                    }
                } else if (std.mem.startsWith(u8, section_name, "reloc.")) {
                    // 'The "reloc." custom sections must come after the "linking" custom section'
                    if (!saw_linking_section) return error.RelocBeforeLinkingSection;

                    // "Relocation sections start with an identifier specifying
                    // which section they apply to, and must be sequenced in
                    // the module after that section."
                    // "Relocation sections can only target code, data and custom sections."
                    const local_section, pos = try readLeb(u32, bytes, pos);
                    const count, pos = try readLeb(u32, bytes, pos);
                    const section: Wasm.ObjectSectionIndex = @fromBackingInt(@intCast(local_section_index_base + local_section));

                    log.debug("found {d} relocations for section={d}", .{ count, section });

                    var prev_offset: u32 = 0;
                    try wasm.object_relocations.ensureUnusedCapacity(gpa, count);
                    for (0..count) |_| {
                        const tag, pos = try readEnum(RelocationType, bytes, pos);
                        const offset, pos = try readLeb(u32, bytes, pos);
                        const index, pos = try readLeb(u32, bytes, pos);

                        if (offset < prev_offset)
                            return diags.failParse(path, "relocation entries not sorted by offset", .{});
                        prev_offset = offset;

                        // The index of a type is no symbol's.
                        if (tag != .type_index_leb and index >= ss.symbol_table.items.len)
                            return diags.failParse(path, "relocation of symbol {d}, which does not exist", .{index});
                        if (tag == .type_index_leb and index >= ss.func_types.items.len) return error.MalformedObject;
                        const sym: @TypeOf(&ss.symbol_table.items[0]) = if (tag == .type_index_leb) undefined else &ss.symbol_table.items[index];

                        // Where code and sections end up is known only after both are written, and
                        // only custom sections are written later than that.
                        switch (tag) {
                            .function_offset_i32, .function_offset_i64, .section_offset_i32 => {
                                if (section == code_section_index or section == data_section_index) {
                                    return diags.failParse(path, "relocation {t} outside of a custom section", .{tag});
                                }
                            },
                            else => {},
                        }

                        switch (tag) {
                            .memory_addr_leb,
                            .memory_addr_sleb,
                            .memory_addr_i32,
                            .memory_addr_rel_sleb,
                            .memory_addr_leb64,
                            .memory_addr_sleb64,
                            .memory_addr_i64,
                            .memory_addr_rel_sleb64,
                            .memory_addr_tls_sleb,
                            .memory_addr_locrel_i32,
                            .memory_addr_tls_sleb64,
                            => {
                                const addend: i32, pos = try readLeb(i32, bytes, pos);
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .data => |data| .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .data = data },
                                        .addend = addend,
                                    },
                                    .data_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = addend,
                                    },
                                    else => return error.RelocationToWrongSymbol,
                                });
                            },
                            .function_offset_i32, .function_offset_i64 => {
                                const addend: i32, pos = try readLeb(i32, bytes, pos);
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .function => .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .function = sym.pointee.function },
                                        .addend = addend,
                                    },
                                    .function_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = addend,
                                    },
                                    else => return error.RelocationToWrongSymbol,
                                });
                            },
                            .section_offset_i32 => {
                                const addend: i32, pos = try readLeb(i32, bytes, pos);
                                if (sym.pointee != .section) return error.RelocationToWrongSymbol;
                                wasm.object_relocations.appendAssumeCapacity(.{
                                    .tag = .section_offset_i32,
                                    .offset = offset,
                                    .pointee = .{ .section = sym.pointee.section },
                                    .addend = addend,
                                });
                            },
                            .type_index_leb => {
                                wasm.object_relocations.appendAssumeCapacity(.{
                                    .tag = .type_index_leb,
                                    .offset = offset,
                                    .pointee = .{ .type_index = ss.func_types.items[index] },
                                    .addend = undefined,
                                });
                            },
                            .function_index_leb,
                            .function_index_i32,
                            .table_index_sleb,
                            .table_index_i32,
                            .table_index_sleb64,
                            .table_index_i64,
                            .table_index_rel_sleb,
                            .table_index_rel_sleb64,
                            => {
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .function => .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .function = sym.pointee.function },
                                        .addend = undefined,
                                    },
                                    .function_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.RelocationToWrongSymbol,
                                });
                            },
                            .global_index_leb, .global_index_i32 => {
                                const got_entry: ?Wasm.GotEntry = switch (sym.pointee) {
                                    .data => |i| Wasm.GotEntry.initData(i),
                                    .function => |i| Wasm.GotEntry.initFunction(i),
                                    .data_import => .{
                                        .kind = .data_import,
                                        .value = @backingInt(sym.name.unwrap().?),
                                    },
                                    .function_import => .{
                                        .kind = .function_import,
                                        .value = @backingInt(sym.name.unwrap().?),
                                    },
                                    else => null,
                                };
                                if (got_entry) |entry| {
                                    const gop = try wasm.got.getOrPut(gpa, entry);
                                    wasm.object_relocations.appendAssumeCapacity(.{
                                        .tag = if (tag == .global_index_leb) .got_index_leb else .got_index_i32,
                                        .offset = offset,
                                        .pointee = .{ .got = @fromBackingInt(@intCast(gop.index)) },
                                        .addend = undefined,
                                    });
                                    continue;
                                }
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .global => .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .global = sym.pointee.global },
                                        .addend = undefined,
                                    },
                                    .global_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.RelocationToWrongSymbol,
                                });
                            },

                            .table_number_leb => {
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .table => .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .table = sym.pointee.table },
                                        .addend = undefined,
                                    },
                                    .table_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.RelocationToWrongSymbol,
                                });
                            },
                            .event_index_leb => {
                                wasm.object_relocations.appendAssumeCapacity(switch (sym.pointee) {
                                    .tag => |tag_index| .{
                                        .tag = .fromType(tag),
                                        .offset = offset,
                                        .pointee = .{ .tag = tag_index },
                                        .addend = undefined,
                                    },
                                    .tag_import => .{
                                        .tag = .fromTypeImport(tag),
                                        .offset = offset,
                                        .pointee = .{ .symbol_name = sym.name.unwrap().? },
                                        .addend = undefined,
                                    },
                                    else => return error.RelocationToWrongSymbol,
                                });
                            },
                        }
                    }

                    try wasm.object_relocations_table.putNoClobber(gpa, section, .{
                        .off = @intCast(wasm.object_relocations.len - count),
                        .len = count,
                    });
                } else if (std.mem.eql(u8, section_name, "target_features")) {
                    opt_features, pos = try parseFeatures(wasm, bytes, pos, path);
                } else if (std.mem.eql(u8, section_name, "producers")) {
                    const fields_len, pos = try readLeb(u32, bytes, pos);
                    for (0..fields_len) |_| {
                        const field_name, pos = try readBytes(bytes, pos);
                        const field = std.meta.stringToEnum(Wasm.Producer.Field, field_name);
                        const values_len, pos = try readLeb(u32, bytes, pos);
                        for (0..values_len) |_| {
                            const name, pos = try readBytes(bytes, pos);
                            const producer_version, pos = try readBytes(bytes, pos);
                            try wasm.object_producers.append(gpa, .{
                                .field = field orelse continue,
                                .name = try wasm.internString(name),
                                .version = try wasm.internString(producer_version),
                                .object_index = object_index,
                            });
                        }
                    }
                } else if (isLinkedCustomSection(section_name)) {
                    const debug_content = bytes[pos..section_end];
                    pos = section_end;

                    const data_off: u32 = @intCast(wasm.string_bytes.items.len);
                    try wasm.string_bytes.appendSlice(gpa, debug_content);

                    try wasm.object_custom_segments.put(gpa, section_index, .{
                        .payload = .{
                            .off = @fromBackingInt(@intCast(data_off)),
                            .len = @intCast(debug_content.len),
                        },
                        .flags = .{},
                        .section_name = try wasm.internString(section_name),
                    });
                } else {
                    pos = section_end;
                }
            },
            .type => {
                const func_types_len, pos = try readLeb(u32, bytes, pos);
                for (try ss.func_types.addManyAsSlice(gpa, func_types_len)) |*func_type| {
                    if (try readByte(bytes, pos) != std.wasm.function_type) return error.ExpectedFuncType;
                    pos += 1;

                    const params, pos = try readBytes(bytes, pos);
                    const returns, pos = try readBytes(bytes, pos);
                    func_type.* = try wasm.addFuncType(.{
                        .params = .fromString(try wasm.internString(params)),
                        .returns = .fromString(try wasm.internString(returns)),
                    });
                }
            },
            .import => {
                const imports_len, pos = try readLeb(u32, bytes, pos);
                for (0..imports_len) |_| {
                    const module_name, pos = try readBytes(bytes, pos);
                    const name, pos = try readBytes(bytes, pos);
                    const kind, pos = try readEnum(std.wasm.ExternalKind, bytes, pos);
                    const interned_module_name = try wasm.internString(module_name);
                    const interned_name = try wasm.internString(name);
                    switch (kind) {
                        .function => {
                            const function, pos = try readLeb(u32, bytes, pos);
                            if (function >= ss.func_types.items.len) return error.MalformedObject;
                            try ss.func_imports.append(gpa, .{
                                .module_name = interned_module_name,
                                .name = interned_name,
                                .function_index = @fromBackingInt(@intCast(function)),
                            });
                        },
                        .memory => {
                            const limits, pos = try readLimits(bytes, pos);
                            if (limits.flags.is_64 != is64)
                                return diags.failParse(path, "object is for {s}-bit WebAssembly", .{if (is64) "32" else "64"});
                            const gop = try wasm.object_memory_imports.getOrPut(gpa, interned_name);
                            if (gop.found_existing) {
                                if (gop.value_ptr.module_name != interned_module_name) {
                                    var err = try diags.addErrorWithNotes(2);
                                    try err.addMsg("memory '{s}' mismatching module names", .{name});
                                    gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{
                                        gop.value_ptr.module_name.slice(wasm),
                                    });
                                    source_location.addNote(&err, "module '{s}' here", .{module_name});
                                }
                                // TODO error for mismatching flags
                                gop.value_ptr.limits_min = @min(gop.value_ptr.limits_min, limits.min);
                                gop.value_ptr.limits_max = @max(gop.value_ptr.limits_max, limits.max);
                            } else {
                                gop.value_ptr.* = .{
                                    .module_name = interned_module_name,
                                    .limits_min = limits.min,
                                    .limits_max = limits.max,
                                    .limits_has_max = limits.flags.has_max,
                                    .limits_is_shared = limits.flags.is_shared,
                                    .source_location = source_location,
                                };
                            }
                        },
                        .global => {
                            const valtype, pos = try readEnum(std.wasm.Valtype, bytes, pos);
                            const mutable = try readByte(bytes, pos) == 0x01;
                            pos += 1;
                            try ss.global_imports.append(gpa, .{
                                .name = interned_name,
                                .valtype = valtype,
                                .mutable = mutable,
                                .module_name = interned_module_name,
                            });
                        },
                        .table => {
                            const ref_type, pos = try readEnum(std.wasm.RefType, bytes, pos);
                            const limits, pos = try readLimits(bytes, pos);
                            // The table of function pointers is the one with indexes of that size.
                            const table_is64 = is64 and interned_name == wasm.preloaded_strings.__indirect_function_table;
                            if (limits.flags.is_64 != table_is64) return diags.failParse(
                                path,
                                "table '{s}' with {s}-bit indexes",
                                .{ name, if (limits.flags.is_64) "64" else "32" },
                            );
                            try ss.table_imports.append(gpa, .{
                                .name = interned_name,
                                .module_name = interned_module_name,
                                .limits_min = limits.min,
                                .limits_max = limits.max,
                                .limits_has_max = limits.flags.has_max,
                                .limits_is_shared = limits.flags.is_shared,
                                .ref_type = ref_type,
                            });
                        },
                        .tag => {
                            const attribute, pos = try readLeb(u8, bytes, pos);
                            if (attribute != 0) return error.UnsupportedTagAttribute;
                            const type_index, pos = try readLeb(u32, bytes, pos);
                            if (type_index >= ss.func_types.items.len) return error.MalformedObject;
                            try ss.tag_imports.append(gpa, .{
                                .module_name = interned_module_name,
                                .name = interned_name,
                                .type_index = @fromBackingInt(@intCast(type_index)),
                            });
                        },
                    }
                }
            },
            .function => {
                const functions_len, pos = try readLeb(u32, bytes, pos);
                for (try ss.func_type_indexes.addManyAsSlice(gpa, functions_len)) |*func_type_index| {
                    const i, pos = try readLeb(u32, bytes, pos);
                    if (i >= ss.func_types.items.len) return error.MalformedObject;
                    func_type_index.* = @fromBackingInt(@intCast(i));
                }
            },
            .table => {
                const tables_len, pos = try readLeb(u32, bytes, pos);
                for (try wasm.object_tables.addManyAsSlice(gpa, tables_len)) |*table| {
                    const ref_type, pos = try readEnum(std.wasm.RefType, bytes, pos);
                    const limits, pos = try readLimits(bytes, pos);
                    if (limits.flags.is_64) return diags.failParse(path, "definition of a table with 64-bit indexes", .{});
                    table.* = .{
                        .name = .none,
                        .module_name = .none,
                        .flags = .{
                            .ref_type = .from(ref_type),
                            .limits_has_max = limits.flags.has_max,
                            .limits_is_shared = limits.flags.is_shared,
                        },
                        .limits_min = limits.min,
                        .limits_max = limits.max,
                    };
                }
            },
            .memory => {
                const memories_len, pos = try readLeb(u32, bytes, pos);
                for (try wasm.object_memories.addManyAsSlice(gpa, memories_len)) |*memory| {
                    const limits, pos = try readLimits(bytes, pos);
                    memory.* = .{
                        .name = .none,
                        .flags = .{
                            .limits_has_max = limits.flags.has_max,
                            .limits_is_shared = limits.flags.is_shared,
                        },
                        .limits_min = limits.min,
                        .limits_max = limits.max,
                    };
                }
            },
            .tag => {
                const tags_len, pos = try readLeb(u32, bytes, pos);
                for (try wasm.object_tags.addManyAsSlice(gpa, tags_len)) |*tag| {
                    const attribute, pos = try readLeb(u8, bytes, pos);
                    if (attribute != 0) return error.UnsupportedTagAttribute;
                    const type_index, pos = try readLeb(u32, bytes, pos);
                    if (type_index >= ss.func_types.items.len) return error.MalformedObject;
                    tag.* = .{
                        .name = .none,
                        .flags = .{},
                        .type_index = ss.func_types.items[type_index],
                        .object_index = object_index,
                    };
                }
            },
            .global => {
                if (global_section_index != null)
                    return diags.failParse(path, "object has more than one global section", .{});
                global_section_index = section_index;

                const section_start = pos;
                const globals_len, pos = try readLeb(u32, bytes, pos);
                for (try wasm.object_globals.addManyAsSlice(gpa, globals_len)) |*global| {
                    const valtype, pos = try readEnum(std.wasm.Valtype, bytes, pos);
                    const mutable = try readByte(bytes, pos) == 0x01;
                    pos += 1;
                    const init_start = pos;
                    const expr, pos = try readInit(wasm, bytes, pos);
                    global.* = .{
                        .name = .none,
                        .flags = .{
                            .global_type = .{
                                .valtype = .from(valtype),
                                .mutable = mutable,
                            },
                        },
                        .expr = expr,
                        .object_index = object_index,
                        .offset = @intCast(init_start - section_start),
                        .size = @intCast(pos - init_start),
                    };
                }
            },
            .@"export" => {
                const exports_len, pos = try readLeb(u32, bytes, pos);
                // Read into scratch space, and then later add this data as if
                // it were extra symbol table entries, but allow merging with
                // existing symbol table data if the name matches.
                for (try ss.exports.addManyAsSlice(gpa, exports_len)) |*exp| {
                    const name, pos = try readBytes(bytes, pos);
                    const kind, pos = try readEnum(std.wasm.ExternalKind, bytes, pos);
                    const index, pos = try readLeb(u32, bytes, pos);
                    const imports_len: usize, const definitions_len: usize = switch (kind) {
                        .function => .{ ss.func_imports.items.len, ss.func_type_indexes.items.len },
                        .table => .{ ss.table_imports.items.len, wasm.object_tables.items.len - tables_start },
                        .memory => .{ 0, wasm.object_memories.items.len - memories_start },
                        .global => .{ ss.global_imports.items.len, wasm.object_globals.items.len - globals_start },
                        .tag => .{ ss.tag_imports.items.len, wasm.object_tags.items.len - tags_start },
                    };
                    try checkIndex(index, false, imports_len, definitions_len);
                    exp.* = .{
                        .name = try wasm.internString(name),
                        .pointee = switch (kind) {
                            .function => .{ .function = @fromBackingInt(@intCast(functions_start + (index - ss.func_imports.items.len))) },
                            .table => .{ .table = @fromBackingInt(@intCast(tables_start + (index - ss.table_imports.items.len))) },
                            .memory => .{ .memory = @fromBackingInt(@intCast(memories_start + index)) },
                            .global => .{ .global = @fromBackingInt(@intCast(globals_start + (index - ss.global_imports.items.len))) },
                            .tag => .{ .tag = @fromBackingInt(@intCast(tags_start + (index - ss.tag_imports.items.len))) },
                        },
                    };
                }
            },
            .start => {
                const index, pos = try readLeb(u32, bytes, pos);
                start_function = @fromBackingInt(@intCast(functions_start + index));
            },
            .element => {
                // element section is not needed for linking, validating it serves no purpose
                pos = section_end;
            },
            .code => {
                if (code_section_index != null)
                    return diags.failParse(path, "object has more than one code section", .{});
                code_section_index = section_index;

                const start = pos;
                const count, pos = try readLeb(u32, bytes, pos);
                for (try wasm.object_functions.addManyAsSlice(gpa, count)) |*elem| {
                    const code_len, pos = try readLeb(u32, bytes, pos);
                    if (code_len > bytes.len - pos) return error.MalformedObject;
                    const offset: u32 = @intCast(pos - start);
                    const payload = try wasm.addRelocatableDataPayload(bytes[pos..][0..code_len]);
                    pos += code_len;
                    elem.* = .{
                        .flags = .{}, // populated from symbol table
                        .name = .none, // populated from symbol table
                        .type_index = undefined, // populated from func_types
                        .code = payload,
                        .offset = offset,
                        .object_index = object_index,
                    };
                }
            },
            .data => {
                if (data_section_index != null)
                    return diags.failParse(path, "object has more than one data section", .{});
                data_section_index = section_index;

                const section_start = pos;
                const count, pos = try readLeb(u32, bytes, pos);
                for (try wasm.object_data_segments.addManyAsSlice(gpa, count)) |*elem| {
                    const flags, pos = try readEnum(DataSegmentFlags, bytes, pos);
                    if (flags == .active_memidx) {
                        const memidx, pos = try readLeb(u32, bytes, pos);
                        if (memidx != 0) return diags.failParse(path, "data section uses mem index {d}", .{memidx});
                    }
                    //const expr, pos = if (flags != .passive) try readInit(wasm, bytes, pos) else .{ .none, pos };
                    if (flags != .passive) pos = try skipInit(bytes, pos);
                    const data_len, pos = try readLeb(u32, bytes, pos);
                    if (data_len > bytes.len - pos) return error.MalformedObject;
                    const segment_start = pos;
                    const payload = try wasm.addRelocatableDataPayload(bytes[pos..][0..data_len]);
                    pos += data_len;
                    elem.* = .{
                        .payload = payload,
                        .name = .none, // Populated from segment_info
                        .flags = .{
                            .is_passive = flags == .passive,
                        }, // Remainder populated from segment_info
                        .offset = @intCast(segment_start - section_start),
                        .object_index = object_index,
                    };
                }
            },
            else => pos = section_end,
        }
        if (pos != section_end) return error.MalformedSection;
    }
    if (!saw_linking_section) return error.MissingLinkingSection;
    if (ss.func_type_indexes.items.len != wasm.object_functions.items.len - functions_start) {
        return diags.failParse(path, "{d} functions declared, and {d} have code", .{
            ss.func_type_indexes.items.len, wasm.object_functions.items.len - functions_start,
        });
    }

    const cpu = comp.root_mod.resolved_target.result.cpu;

    if (has_tls) {
        if (!cpu.has(.wasm, .atomics))
            return diags.failParse(path, "object has TLS segment but target CPU feature atomics is disabled", .{});
        if (!cpu.has(.wasm, .bulk_memory))
            return diags.failParse(path, "object has TLS segment but target CPU feature bulk_memory is disabled", .{});
    }

    // The section is missing in objects made for no more than the first version of WebAssembly.
    const features = opt_features orelse @as(Wasm.Feature.Set, .fromString(try wasm.internString("")));
    for (features.slice(wasm)) |feat| {
        log.debug("feature: {s}{s}", .{ @tagName(feat.prefix), @tagName(feat.tag) });
        switch (feat.prefix) {
            .invalid => unreachable,
            .@"-" => switch (feat.tag) {
                .@"shared-mem" => if (comp.config.shared_memory) {
                    return diags.failParse(path, "object forbids shared-mem but compilation enables it", .{});
                },
                .memory64 => if (is64) return diags.failParse(path, "object forbids memory64", .{}),
                else => {
                    const f = feat.tag.toCpuFeature().?;
                    if (cpu.has(.wasm, f)) {
                        return diags.failParse(
                            path,
                            "object forbids {s} but specified target features include {s}",
                            .{ @tagName(feat.tag), @tagName(f) },
                        );
                    }
                },
            },
            .@"+", .@"=" => switch (feat.tag) {
                .@"shared-mem" => if (!comp.config.shared_memory) {
                    return diags.failParse(path, "object requires shared-mem but compilation disables it", .{});
                },
                .memory64 => if (!is64) return diags.failParse(path, "object is for 64-bit WebAssembly", .{}),
                else => {
                    const f = feat.tag.toCpuFeature().?;
                    if (!cpu.has(.wasm, f)) {
                        return diags.failParse(
                            path,
                            "object requires {s} but specified target features exclude {s}",
                            .{ @tagName(feat.tag), @tagName(f) },
                        );
                    }
                },
            },
        }
    }

    // Apply function type information.
    for (ss.func_type_indexes.items, wasm.object_functions.items[functions_start..]) |func_type, *func| {
        func.type_index = func_type.ptr(ss).*;
    }

    // Check for indirect function table in case of an MVP object file.
    legacy_indirect_function_table: {
        // If there is a symbol for each import table, this is not a legacy object file.
        if (ss.table_imports.items.len == table_import_symbol_count) break :legacy_indirect_function_table;
        if (table_import_symbol_count != 0) {
            return diags.failParse(path, "expected a table entry symbol for each of the {d} table(s), but instead got {d} symbols.", .{
                ss.table_imports.items.len, table_import_symbol_count,
            });
        }
        // MVP object files cannot have any table definitions, only imports
        // (for the indirect function table).
        const tables = wasm.object_tables.items[tables_start..];
        if (tables.len > 0) {
            return diags.failParse(path, "table definition without representing table symbols", .{});
        }
        if (ss.table_imports.items.len != 1) {
            return diags.failParse(path, "found more than one table import, but no representing table symbols", .{});
        }
        const table_import_name = ss.table_imports.items[0].name;
        if (table_import_name != wasm.preloaded_strings.__indirect_function_table) {
            return diags.failParse(path, "non-indirect function table import '{s}' is missing a corresponding symbol", .{
                table_import_name.slice(wasm),
            });
        }

        try ss.symbol_table.append(gpa, .{
            .flags = .{
                .undefined = true,
                .no_strip = true,
            },
            .name = table_import_name.toOptional(),
            .pointee = .{ .table_import = @fromBackingInt(@intCast(0)) },
        });
    }

    // Apply symbol table information.
    for (ss.symbol_table.items) |symbol| switch (symbol.pointee) {
        .function_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                continue;
            }
            const gop = try wasm.object_function_imports.getOrPut(gpa, name);
            const fn_ty_index = ptr.function_index.ptr(ss).*;
            if (gop.found_existing) {
                if (gop.value_ptr.type != fn_ty_index) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching function signatures", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "imported as {f} here", .{
                        gop.value_ptr.type.fmt(wasm),
                    });
                    source_location.addNote(&err, "imported as {f} here", .{fn_ty_index.fmt(wasm)});
                    continue;
                }
                // There is a definition, so nothing is imported.
                if (gop.value_ptr.resolution != .unresolved) continue;
                if (gop.value_ptr.module_name != ptr.module_name.toOptional()) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching module names", .{name.slice(wasm)});
                    if (gop.value_ptr.module_name.slice(wasm)) |module_name| {
                        gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{module_name});
                    } else {
                        gop.value_ptr.source_location.addNote(&err, "no module here", .{});
                    }
                    source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                    continue;
                }
                if (gop.value_ptr.name != ptr.name) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching import names", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                    source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                    continue;
                }
                strengthenImport(&gop.value_ptr.flags, symbol.flags);
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name.toOptional(),
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                    .type = fn_ty_index,
                };
            }
        },
        .global_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                continue;
            }
            const gop = try wasm.object_global_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_ty = gop.value_ptr.type();
                if (ptr.valtype != existing_ty.valtype) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching global types", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "type {s} here", .{@tagName(existing_ty.valtype)});
                    source_location.addNote(&err, "type {s} here", .{@tagName(ptr.valtype)});
                    continue;
                }
                if (ptr.mutable != existing_ty.mutable) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching global mutability", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{s} here", .{
                        if (existing_ty.mutable) "mutable" else "not mutable",
                    });
                    source_location.addNote(&err, "{s} here", .{
                        if (ptr.mutable) "mutable" else "not mutable",
                    });
                    continue;
                }
                if (gop.value_ptr.resolution != .unresolved) continue;
                if (gop.value_ptr.module_name != ptr.module_name.toOptional()) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching module names", .{name.slice(wasm)});
                    if (gop.value_ptr.module_name.slice(wasm)) |module_name| {
                        gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{module_name});
                    } else {
                        gop.value_ptr.source_location.addNote(&err, "no module here", .{});
                    }
                    source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                    continue;
                }
                if (gop.value_ptr.name != ptr.name) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching import names", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                    source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                    continue;
                }
                if (gop.value_ptr.resolution == .unresolved) strengthenImport(&gop.value_ptr.flags, symbol.flags);
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name.toOptional(),
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                };
                gop.value_ptr.flags.global_type = .{
                    .valtype = .from(ptr.valtype),
                    .mutable = ptr.mutable,
                };
            }
        },
        .table_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                continue;
            }
            const gop = try wasm.object_table_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_reftype = gop.value_ptr.flags.ref_type.to();
                if (ptr.ref_type != existing_reftype) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching table reftypes", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{s} here", .{@tagName(existing_reftype)});
                    source_location.addNote(&err, "{s} here", .{@tagName(ptr.ref_type)});
                    continue;
                }
                if (gop.value_ptr.resolution != .unresolved) continue;
                if (gop.value_ptr.module_name != ptr.module_name) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching module names", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "module '{s}' here", .{
                        gop.value_ptr.module_name.slice(wasm),
                    });
                    source_location.addNote(&err, "module '{s}' here", .{ptr.module_name.slice(wasm)});
                    continue;
                }
                if (gop.value_ptr.name != ptr.name) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching import names", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "imported as '{s}' here", .{gop.value_ptr.name.slice(wasm)});
                    source_location.addNote(&err, "imported as '{s}' here", .{ptr.name.slice(wasm)});
                    continue;
                }
                if (symbol.flags.binding == .strong) gop.value_ptr.flags.binding = .strong;
                if (!symbol.flags.visibility_hidden) gop.value_ptr.flags.visibility_hidden = false;
                if (symbol.flags.no_strip) gop.value_ptr.flags.no_strip = true;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name,
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                    .limits_min = ptr.limits_min,
                    .limits_max = ptr.limits_max,
                };
                gop.value_ptr.flags.limits_has_max = ptr.limits_has_max;
                gop.value_ptr.flags.limits_is_shared = ptr.limits_is_shared;
                gop.value_ptr.flags.ref_type = .from(ptr.ref_type);
            }
        },
        .tag_import => |index| {
            const ptr = index.ptr(ss);
            const name = symbol.name.unwrap() orelse ptr.name;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                continue;
            }
            const type_index = ptr.type_index.ptr(ss).*;
            const gop = try wasm.object_tag_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.type != type_index) {
                    try addTagMismatch(wasm, name, gop.value_ptr, source_location, type_index);
                    continue;
                }
                if (gop.value_ptr.resolution == .unresolved) strengthenImport(&gop.value_ptr.flags, symbol.flags);
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = ptr.module_name.toOptional(),
                    .name = ptr.name,
                    .source_location = source_location,
                    .resolution = .unresolved,
                    .type = type_index,
                };
            }
        },
        .tag => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            ptr.name = symbol.name;
            ptr.flags = symbol.flags;
            if (symbol.flags.binding == .local) continue; // No participation in symbol resolution.
            const name = symbol.name.unwrap().?;
            const gop = try wasm.object_tag_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.type != ptr.type_index) {
                    try addTagMismatch(wasm, name, gop.value_ptr, source_location, ptr.type_index);
                    continue;
                }
                if (gop.value_ptr.resolution != .unresolved and gop.value_ptr.flags.binding != .weak) {
                    if (ptr.flags.binding == .weak or inclusion == .available) continue; // Keep the existing one.
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol collision: {s}", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "exported here", .{});
                    source_location.addNote(&err, "exported here", .{});
                    continue;
                }
            }
            gop.value_ptr.* = .{
                .flags = symbol.flags,
                .module_name = host_name,
                .name = name,
                .source_location = source_location,
                .resolution = .fromObjectTag(index),
                .type = ptr.type_index,
            };
        },
        .data_import => {
            const name = symbol.name.unwrap().?;
            if (symbol.flags.binding == .local) {
                diags.addParseError(path, "local symbol '{s}' references import", .{name.slice(wasm)});
                continue;
            }
            const gop = try wasm.object_data_imports.getOrPut(gpa, name);
            if (!gop.found_existing) gop.value_ptr.* = .{
                .flags = symbol.flags,
                .source_location = source_location,
                .resolution = .unresolved,
            } else if (gop.value_ptr.resolution == .unresolved) {
                strengthenImport(&gop.value_ptr.flags, symbol.flags);
            }
        },
        .function => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            ptr.name = symbol.name;
            ptr.flags = symbol.flags;
            if (symbol.flags.binding == .local) continue; // No participation in symbol resolution.
            const name = symbol.name.unwrap().?;
            const gop = try wasm.object_function_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.type != ptr.type_index) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("function signature mismatch: {s}", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "exported as {f} here", .{
                        ptr.type_index.fmt(wasm),
                    });
                    const word = if (gop.value_ptr.resolution == .unresolved) "imported" else "exported";
                    source_location.addNote(&err, "{s} as {f} here", .{ word, gop.value_ptr.type.fmt(wasm) });
                    continue;
                }
                if (gop.value_ptr.resolution == .unresolved or gop.value_ptr.flags.binding == .weak) {
                    // Intentional: if they're both weak, take the last one.
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.module_name = host_name;
                    gop.value_ptr.resolution = .fromObjectFunction(wasm, index);
                    gop.value_ptr.flags = symbol.flags;
                    continue;
                }
                if (ptr.flags.binding == .weak) {
                    // Keep the existing one.
                    continue;
                }
                if (inclusion == .available) continue; // The first definition stays.
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {s}", .{name.slice(wasm)});
                gop.value_ptr.source_location.addNote(&err, "exported as {f} here", .{ptr.type_index.fmt(wasm)});
                source_location.addNote(&err, "exported as {f} here", .{gop.value_ptr.type.fmt(wasm)});
                continue;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .module_name = host_name,
                    .name = name,
                    .source_location = source_location,
                    .resolution = .fromObjectFunction(wasm, index),
                    .type = ptr.type_index,
                };
            }
        },
        .global => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            const global_type = ptr.flags.global_type;
            ptr.name = symbol.name;
            ptr.flags = symbol.flags;
            ptr.flags.global_type = global_type;
            if (symbol.flags.binding == .local) continue; // No participation in symbol resolution.
            const name = symbol.name.unwrap().?;
            const new_ty = ptr.type();
            const gop = try wasm.object_global_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_ty = gop.value_ptr.type();
                if (new_ty.valtype != existing_ty.valtype) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching global types", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "type {s} here", .{@tagName(existing_ty.valtype)});
                    source_location.addNote(&err, "type {s} here", .{@tagName(new_ty.valtype)});
                    continue;
                }
                if (new_ty.mutable != existing_ty.mutable) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching global mutability", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{s} here", .{
                        if (existing_ty.mutable) "mutable" else "not mutable",
                    });
                    source_location.addNote(&err, "{s} here", .{
                        if (new_ty.mutable) "mutable" else "not mutable",
                    });
                    continue;
                }
                if (gop.value_ptr.resolution == .unresolved or gop.value_ptr.flags.binding == .weak) {
                    // Intentional: if they're both weak, take the last one.
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.module_name = host_name;
                    gop.value_ptr.resolution = .fromObjectGlobal(wasm, index);
                    gop.value_ptr.flags = ptr.flags;
                    continue;
                }
                if (ptr.flags.binding == .weak) {
                    // Keep the existing one.
                    continue;
                }
                if (inclusion == .available) continue; // The first definition stays.
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {s}", .{name.slice(wasm)});
                gop.value_ptr.source_location.addNote(&err, "exported as {s} here", .{@tagName(existing_ty.valtype)});
                source_location.addNote(&err, "exported as {s} here", .{@tagName(new_ty.valtype)});
                continue;
            } else {
                gop.value_ptr.* = .{
                    .flags = ptr.flags,
                    .module_name = .none,
                    .name = name,
                    .source_location = source_location,
                    .resolution = .fromObjectGlobal(wasm, index),
                };
            }
        },
        .table => |i| {
            assert(!symbol.flags.undefined);
            const ptr = i.ptr(wasm);
            const definition = ptr.flags;
            ptr.name = symbol.name;
            ptr.flags = symbol.flags;
            ptr.flags.ref_type = definition.ref_type;
            ptr.flags.limits_has_max = definition.limits_has_max;
            ptr.flags.limits_is_shared = definition.limits_is_shared;
            if (symbol.flags.binding == .local) continue; // No participation in symbol resolution.
            const name = symbol.name.unwrap().?;
            const gop = try wasm.object_table_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                const existing_reftype = gop.value_ptr.flags.ref_type;
                if (existing_reftype != ptr.flags.ref_type) {
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol '{s}' mismatching table reftypes", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "{t} here", .{existing_reftype});
                    source_location.addNote(&err, "{t} here", .{ptr.flags.ref_type});
                    continue;
                }
                if (gop.value_ptr.resolution != .unresolved and gop.value_ptr.flags.binding != .weak) {
                    if (ptr.flags.binding == .weak or inclusion == .available) continue; // Keep the existing one.
                    var err = try diags.addErrorWithNotes(2);
                    try err.addMsg("symbol collision: {s}", .{name.slice(wasm)});
                    gop.value_ptr.source_location.addNote(&err, "defined here", .{});
                    source_location.addNote(&err, "defined here", .{});
                    continue;
                }
            }
            gop.value_ptr.* = .{
                .flags = ptr.flags,
                .module_name = wasm.preloaded_strings.env,
                .name = name,
                .source_location = source_location,
                .resolution = .fromObjectTable(i),
                .limits_min = ptr.limits_min,
                .limits_max = ptr.limits_max,
            };
        },
        .data => |index| {
            assert(!symbol.flags.undefined);
            const ptr = index.ptr(wasm);
            const name = ptr.name;
            assert(name.toOptional() == symbol.name);
            ptr.flags = symbol.flags;
            if (symbol.flags.binding == .local) continue; // No participation in symbol resolution.
            const gop = try wasm.object_data_imports.getOrPut(gpa, name);
            if (gop.found_existing) {
                if (gop.value_ptr.resolution == .unresolved or gop.value_ptr.flags.binding == .weak) {
                    // Intentional: if they're both weak, take the last one.
                    gop.value_ptr.source_location = source_location;
                    gop.value_ptr.resolution = .fromObjectDataIndex(wasm, index);
                    gop.value_ptr.flags = symbol.flags;
                    continue;
                }
                if (ptr.flags.binding == .weak) {
                    // Keep the existing one.
                    continue;
                }
                if (inclusion == .available) continue; // The first definition stays.
                var err = try diags.addErrorWithNotes(2);
                try err.addMsg("symbol collision: {s}", .{name.slice(wasm)});
                gop.value_ptr.source_location.addNote(&err, "exported here", .{});
                source_location.addNote(&err, "exported here", .{});
                continue;
            } else {
                gop.value_ptr.* = .{
                    .flags = symbol.flags,
                    .source_location = source_location,
                    .resolution = .fromObjectDataIndex(wasm, index),
                };
            }
        },
        .section => |i| {
            // Name is provided by the section directly; symbol table does not have it.
            //const ptr = i.ptr(wasm);
            //ptr.flags = symbol.flags;
            _ = i;
            if (symbol.flags.undefined and symbol.flags.binding == .local) {
                const name = symbol.name.slice(wasm).?;
                diags.addParseError(path, "local symbol '{s}' references import", .{name});
            }
        },
    };

    // Apply export section info. This is done after the symbol table above so
    // that the symbol table can take precedence, overriding the export name.
    for (ss.exports.items) |*exp| {
        switch (exp.pointee) {
            .function => |index| {
                const ptr = index.ptr(wasm);
                const export_name = exp.name.toOptional();
                if (ptr.name == .none) {
                    ptr.name = export_name;
                } else if (ptr.name != export_name) {
                    // `__attribute__((export_name("...")))`; everything else goes by the symbol.
                    try wasm.object_export_names.put(gpa, index, exp.name);
                }
                ptr.flags.exported = true;
            },
            inline .table, .memory, .global, .tag => |index| {
                const ptr = index.ptr(wasm);
                if (ptr.name == .none) ptr.name = exp.name.toOptional();
                ptr.flags.exported = true;
            },
        }
    }

    // Apply segment_info.
    const data_segments = wasm.object_data_segments.items[data_segment_start..];
    if (data_segments.len != ss.segment_info.items.len) {
        return diags.failParse(path, "expected {d} segment_info entries; found {d}", .{
            data_segments.len, ss.segment_info.items.len,
        });
    }
    for (data_segments, ss.segment_info.items) |*data, info| {
        data.name = info.name.toOptional();
        data.flags = .{
            .is_passive = data.flags.is_passive,
            .strings = info.flags.strings,
            .tls = info.flags.tls,
            .retain = info.flags.retain,
            .alignment = info.flags.alignment,
        };
    }

    for (wasm.object_init_funcs.items[init_funcs_start..]) |init_func| {
        const func = init_func.function_index.ptr(wasm);
        const params = func.type_index.ptr(wasm).params.slice(wasm);
        if (params.len != 0) diags.addError("constructor function '{s}' has non-empty parameter list", .{
            func.name.slice(wasm).?,
        });
    }

    const functions_len: u32 = @intCast(wasm.object_functions.items.len - functions_start);
    if (functions_len > 0 and code_section_index == null)
        return diags.failParse(path, "code section missing ({d} functions)", .{functions_len});

    return .{
        .version = version,
        .path = path,
        .archive_member_name = try wasm.internOptionalString(archive_member_name),
        .start_function = start_function,
        .features = features,
        .functions = .{
            .off = functions_start,
            .len = functions_len,
        },
        .function_imports = .{
            .off = function_imports_start,
            .len = @intCast(wasm.object_function_imports.entries.len - function_imports_start),
        },
        .global_imports = .{
            .off = global_imports_start,
            .len = @intCast(wasm.object_global_imports.entries.len - global_imports_start),
        },
        .table_imports = .{
            .off = table_imports_start,
            .len = @intCast(wasm.object_table_imports.entries.len - table_imports_start),
        },
        .data_imports = .{
            .off = data_imports_start,
            .len = @intCast(wasm.object_data_imports.entries.len - data_imports_start),
        },
        .init_funcs = .{
            .off = init_funcs_start,
            .len = @intCast(wasm.object_init_funcs.items.len - init_funcs_start),
        },
        .comdats = .{
            .off = comdats_start,
            .len = @intCast(wasm.object_comdats.items.len - comdats_start),
        },
        .custom_segments = .{
            .off = custom_segment_start,
            .len = @intCast(wasm.object_custom_segments.entries.len - custom_segment_start),
        },
        .code_section_index = code_section_index,
        .global_section_index = global_section_index,
        .data_section_index = data_section_index,
        .is_included = inclusion == .must_link,
    };
}

/// Custom sections whose contents are put one after another into the output. Those left out here are
/// about the object itself, or are written by the linker.
fn isLinkedCustomSection(name: []const u8) bool {
    const own = std.StaticStringMap(void).initComptime(.{
        .{"name"},
        .{"producers"},
        .{"target_features"},
        .{"build_id"},
        .{"sourceMappingURL"},
        .{"external_debug_info"},
        .{"dylink"},
        .{"dylink.0"},
        // What compilers leave for themselves.
        .{".llvmbc"},
        .{".llvmcmd"},
        .{".llvm.lto"},
        .{".sig_lto"},
    });
    // The hints for branches count from the first function of the module.
    return !own.has(name) and !std.mem.startsWith(u8, name, "metadata.code.");
}

fn addTagMismatch(
    wasm: *Wasm,
    name: Wasm.String,
    existing: *const Wasm.TagImport,
    source_location: Wasm.SourceLocation,
    type_index: Wasm.FunctionType.Index,
) !void {
    var err = try wasm.base.comp.link_diags.addErrorWithNotes(2);
    try err.addMsg("exception tag '{s}' with different types", .{name.slice(wasm)});
    existing.source_location.addNote(&err, "{f} here", .{existing.type.fmt(wasm)});
    source_location.addNote(&err, "{f} here", .{type_index.fmt(wasm)});
}

/// A symbol that several objects refer to is as important as the most demanding of them says.
fn strengthenImport(existing: *Wasm.SymbolFlags, new: Wasm.SymbolFlags) void {
    if (new.binding == .strong) existing.binding = .strong;
    if (new.no_strip) existing.no_strip = true;
    if (new.must_link) existing.must_link = true;
}

/// Based on the "features" custom section, parses it into a list of
/// features that tell the linker what features were enabled and may be mandatory
/// to be able to link.
fn parseFeatures(
    wasm: *Wasm,
    bytes: []const u8,
    start_pos: usize,
    path: Path,
) error{ OutOfMemory, AlreadyReported, MalformedObject }!struct { Wasm.Feature.Set, usize } {
    const gpa = wasm.base.comp.gpa;
    const diags = &wasm.base.comp.link_diags;
    const features_len, var pos = try readLeb(u32, bytes, start_pos);
    if (features_len > bytes.len) return error.MalformedObject;
    // This temporary allocation could be avoided by using the string_bytes buffer as a scratch space.
    const feature_buffer = try gpa.alloc(Wasm.Feature, features_len);
    defer gpa.free(feature_buffer);
    for (feature_buffer) |*feature| {
        const prefix: Wasm.Feature.Prefix = switch (try readByte(bytes, pos)) {
            '-' => .@"-",
            '+' => .@"+",
            '=' => .@"=",
            else => |b| return diags.failParse(path, "invalid feature prefix: 0x{x}", .{b}),
        };
        pos += 1;
        const name, pos = try readBytes(bytes, pos);
        const tag = std.meta.stringToEnum(Wasm.Feature.Tag, name) orelse {
            return diags.failParse(path, "unrecognized wasm feature in object: {s}", .{name});
        };
        feature.* = .{
            .prefix = prefix,
            .tag = tag,
        };
    }
    std.mem.sortUnstable(Wasm.Feature, feature_buffer, {}, Wasm.Feature.lessThan);

    return .{
        .fromString(try wasm.internString(@ptrCast(feature_buffer))),
        pos,
    };
}

/// An index that is either one of an import, which come first, or one of a definition.
fn checkIndex(index: u32, is_import: bool, imports_len: usize, definitions_len: usize) error{MalformedObject}!void {
    if ((index < imports_len) != is_import) return error.MalformedObject;
    if (index >= imports_len + definitions_len) return error.MalformedObject;
}

fn readByte(bytes: []const u8, pos: usize) error{MalformedObject}!u8 {
    if (pos >= bytes.len) return error.MalformedObject;
    return bytes[pos];
}

fn readLeb(comptime T: type, bytes: []const u8, pos: usize) error{MalformedObject}!struct { T, usize } {
    if (pos >= bytes.len) return error.MalformedObject;
    var reader: std.Io.Reader = .fixed(bytes[pos..]);
    const value = reader.takeLeb128(T) catch return error.MalformedObject;
    return .{ value, pos + reader.seek };
}

fn readBytes(bytes: []const u8, start_pos: usize) error{MalformedObject}!struct { []const u8, usize } {
    const len, const pos = try readLeb(u32, bytes, start_pos);
    if (len > bytes.len - pos) return error.MalformedObject;
    return .{
        bytes[pos..][0..len],
        pos + len,
    };
}

fn readEnum(comptime T: type, bytes: []const u8, pos: usize) error{MalformedObject}!struct { T, usize } {
    const Tag = @typeInfo(T).@"enum".tag_type;
    const int, const new_pos = try readLeb(Tag, bytes, pos);
    return .{ std.enums.fromInt(T, int) orelse return error.MalformedObject, new_pos };
}

fn readLimits(bytes: []const u8, start_pos: usize) error{MalformedObject}!struct { std.wasm.Limits, usize } {
    const flags: std.wasm.Limits.Flags = @bitCast(try readByte(bytes, start_pos));
    // With 64-bit addresses the numbers have 64 bits as well. No memory has that many pages.
    const min, const max_pos = try readLeb(u64, bytes, start_pos + 1);
    const max, const end_pos = if (flags.has_max) try readLeb(u64, bytes, max_pos) else .{ @as(u64, 0), max_pos };
    return .{ .{
        .flags = flags,
        .min = std.math.lossyCast(u32, min),
        .max = std.math.lossyCast(u32, max),
    }, end_pos };
}

fn readInit(wasm: *Wasm, bytes: []const u8, pos: usize) !struct { Wasm.Expr, usize } {
    const end_pos = try skipInit(bytes, pos); // one after the end opcode
    return .{ try wasm.addExpr(bytes[pos..end_pos]), end_pos };
}

pub fn exprEndPos(bytes: []const u8, pos: usize) error{ InvalidInitOpcode, MalformedObject }!usize {
    const opcode = try readByte(bytes, pos);
    return switch (std.enums.fromInt(std.wasm.Opcode, opcode) orelse return error.InvalidInitOpcode) {
        .i32_const => (try readLeb(i32, bytes, pos + 1))[1],
        .i64_const => (try readLeb(i64, bytes, pos + 1))[1],
        .f32_const => pos + 5,
        .f64_const => pos + 9,
        .global_get => (try readLeb(u32, bytes, pos + 1))[1],
        else => return error.InvalidInitOpcode,
    };
}

fn skipInit(bytes: []const u8, pos: usize) !usize {
    const end_pos = try exprEndPos(bytes, pos);
    const op, const final_pos = try readEnum(std.wasm.Opcode, bytes, end_pos);
    if (op != .end) return error.InitExprMissingEnd;
    return final_pos;
}

test "readers refuse what is cut off" {
    const expectError = std.testing.expectError;
    try expectError(error.MalformedObject, readLeb(u32, &.{ 0x80, 0x80 }, 0));
    try expectError(error.MalformedObject, readLeb(u32, &.{1}, 1));
    try std.testing.expectEqual(@as(u32, 300), (try readLeb(u32, &.{ 0xac, 0x02 }, 0))[0]);
    try expectError(error.MalformedObject, readBytes(&.{ 3, 'a', 'b' }, 0));
    try std.testing.expectEqualStrings("ab", (try readBytes(&.{ 2, 'a', 'b' }, 0))[0]);
    try expectError(error.MalformedObject, readEnum(SubsectionType, &.{4}, 0));
    try expectError(error.MalformedObject, readLimits(&.{ 1, 2 }, 0));
    try expectError(error.InvalidInitOpcode, exprEndPos(&.{0x6a}, 0));
    try checkIndex(1, true, 2, 0);
    try checkIndex(2, false, 2, 1);
    try expectError(error.MalformedObject, checkIndex(1, false, 2, 1));
    try expectError(error.MalformedObject, checkIndex(3, false, 2, 1));
}
