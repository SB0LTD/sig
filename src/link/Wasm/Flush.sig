//! Temporary, dynamically allocated structures used only during flush.
//! Could be constructed fresh each time, or kept around between updates to reduce heap allocations.

const Flush = @This();
const Wasm = @import("../Wasm.sig");
const Object = @import("Object.sig");
const Debug = @import("Debug.sig");
const Zcu = @import("../../Zcu.sig");
const Alignment = Wasm.Alignment;
const String = Wasm.String;
const InternPool = @import("../../InternPool.sig");
const Compilation = @import("../../Compilation.sig");
const link = @import("../../link.sig");
const Mir = @import("../../codegen/wasm/Mir.sig");

const build_options = @import("build_options");

const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const leb = std.leb;
const log = std.log.scoped(.link);
const assert = std.safety.assert;
const ArrayList = std.ArrayList;

/// Ordered list of data segments that will appear in the final binary.
/// When sorted, to-be-merged segments will be made adjacent.
/// Values are virtual address.
data_segments: std.array_hash_map.Auto(Wasm.DataSegmentId, u32) = .empty,
/// Each time a `data_segment` offset equals zero it indicates a new group, and
/// the next element in this array will contain the total merged segment size.
/// Value is the virtual memory address of the end of the segment.
data_segment_groups: ArrayList(DataSegmentGroup) = .empty,

binary_bytes: ArrayList(u8) = .empty,
missing_exports: std.array_hash_map.Auto(String, void) = .empty,
function_imports: std.array_hash_map.Auto(String, Wasm.FunctionImportId) = .empty,
intrinsic_function_imports: std.array_hash_map.Auto(String, Wasm.FunctionType.Index) = .empty,
/// Function aliases emitted after function symbols.
function_export_symbols: std.array_hash_map.Auto(String, FunctionExportSymbol) = .empty,
global_imports: std.array_hash_map.Auto(String, Wasm.GlobalImportId) = .empty,
data_imports: std.array_hash_map.Auto(String, Wasm.DataImportId) = .empty,
/// Data aliases emitted after data symbols.
data_exports: std.array_hash_map.Auto(String, DataExportSymbol) = .empty,

indirect_function_table: std.array_hash_map.Auto(Wasm.OutputFunctionIndex, void) = .empty,
sorted_init_funcs: std.ArrayList(Wasm.InitFunc) = .empty,

/// A subset of the full interned function type list created only during flush.
func_types: std.array_hash_map.Auto(Wasm.FunctionType.Index, void) = .empty,

enum_tag_name_table: std.array_hash_map.Auto(InternPool.Index, u32) = .empty,

code_relocs: std.ArrayList(Relocation) = .empty,
data_relocs: std.ArrayList(Relocation) = .empty,
custom_relocs: std.ArrayList(Relocation) = .empty,

/// For each of `Wasm.functions` that comes from an object, where its code is in the code section,
/// counted from the number of functions. `no_offset` for the others.
function_offsets: std.ArrayList(u32) = .empty,
/// Custom sections of objects, in the order in which their names first appear.
custom_sections: std.array_hash_map.Auto(String, CustomSection) = .empty,
/// Where in the section of the same name in the output the one of an object begins.
custom_section_offsets: std.array_hash_map.Auto(Wasm.ObjectSectionIndex, u32) = .empty,

/// What is said about the program's own functions.
debug: Debug = .{},

/// Data that is exported, each with a global that holds its address.
exported_data: ArrayList(ExportedData) = .empty,
/// Exports from the command line of what the linker itself defines, such as `__heap_base`.
exported_linker_data: ArrayList(String) = .empty,
/// Functions that the host calls instead of the exported ones, by the name of the export.
command_exports: std.array_hash_map.Auto(String, CommandExport) = .empty,

/// For debug purposes only.
memory_layout_finished: bool = false,

virtual_addrs: VirtualAddrs = undefined,

/// Runs the constructors before a function and `__wasm_call_dtors` after it, see `addCommandExports`.
pub const CommandExport = struct {
    function: Wasm.FunctionImport.Resolution,
    symbol_name: String,

    /// Index into `command_exports`.
    pub const Index = enum(u32) {
        _,

        pub fn ptr(index: Index, wasm: *const Wasm) *CommandExport {
            return &wasm.flush_buffer.command_exports.values()[@backingInt(index)];
        }
    };
};

/// Index into `func_types`.
pub const FuncTypeIndex = enum(u32) {
    _,

    pub fn fromTypeIndex(i: Wasm.FunctionType.Index, f: *const Flush) FuncTypeIndex {
        return @fromBackingInt(@intCast(f.func_types.getIndex(i).?));
    }
};

const ExportedData = struct {
    name: String,
    /// In position-independent output relative to `__memory_base`.
    addr: u32,
};

/// Index into SYMTAB_FUNCTION.
const FunctionSymbolIndex = enum(u32) {
    _,

    fn fromOutputFunctionIndex(i: Wasm.OutputFunctionIndex) FunctionSymbolIndex {
        return @fromBackingInt(@backingInt(i));
    }

    fn fromObjectFunctionHandlingWeak(wasm: *const Wasm, index: Wasm.ObjectFunctionIndex) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromObjectFunctionHandlingWeak(wasm, index));
    }

    fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromIpNav(wasm, nav_index));
    }

    fn fromTagIndexType(wasm: *const Wasm, ip_index: InternPool.Index) FunctionSymbolIndex {
        return fromOutputFunctionIndex(.fromTagIndexType(wasm, ip_index));
    }

    fn fromSymbolName(wasm: *const Wasm, name: String) FunctionSymbolIndex {
        const f = &wasm.flush_buffer;
        if (f.function_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        if (f.intrinsic_function_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(
            f.function_imports.entries.len + i,
        ));
        if (f.function_export_symbols.getIndex(name)) |i| return @fromBackingInt(@intCast(
            f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
                wasm.functions.entries.len + i,
        ));
        return fromOutputFunctionIndex(.fromSymbolName(wasm, name));
    }
};

/// Index into SYMTAB_DATA.
const DataSymbolIndex = enum(u32) {
    _,

    fn fromOutputDataIndex(i: Wasm.OutputDataIndex) DataSymbolIndex {
        return @fromBackingInt(@backingInt(i));
    }

    fn fromResolution(wasm: *const Wasm, resolution: Wasm.ObjectDataImport.Resolution) DataSymbolIndex {
        return fromOutputDataIndex(Wasm.OutputDataIndex.fromResolution(wasm, resolution).?);
    }

    fn fromObjectData(wasm: *const Wasm, index: Wasm.ObjectData.Index) DataSymbolIndex {
        return fromOutputDataIndex(.fromObjectData(wasm, index));
    }

    fn fromUav(wasm: *const Wasm, ip_index: InternPool.Index) DataSymbolIndex {
        return fromOutputDataIndex(.fromUav(wasm, ip_index));
    }

    fn fromNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) DataSymbolIndex {
        return fromOutputDataIndex(.fromNav(wasm, nav_index));
    }

    fn fromSymbolName(wasm: *const Wasm, name: String) DataSymbolIndex {
        const f = &wasm.flush_buffer;
        if (f.data_imports.getIndex(name)) |i| return @fromBackingInt(@intCast(i));
        if (f.data_exports.getIndex(name)) |i| return @fromBackingInt(@intCast(
            f.data_imports.entries.len + wasm.datas.entries.len + i,
        ));
        return fromOutputDataIndex(.fromSymbolName(wasm, name));
    }
};

/// Index into `indirect_function_table`.
const IndirectFunctionTableIndex = enum(u32) {
    /// What refers only weakly to a function that is defined nowhere has a null pointer.
    null = std.math.maxInt(u32),
    _,

    fn fromObjectFunctionHandlingWeak(wasm: *const Wasm, index: Wasm.ObjectFunctionIndex) IndirectFunctionTableIndex {
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromObjectFunctionHandlingWeak(wasm, index));
    }

    fn fromSymbolName(wasm: *const Wasm, name: String) IndirectFunctionTableIndex {
        if (isUndefinedWeak(wasm, name)) return .null;
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromSymbolName(wasm, name));
    }

    fn fromOutputFunctionIndex(f: *const Flush, i: Wasm.OutputFunctionIndex) IndirectFunctionTableIndex {
        return @fromBackingInt(@intCast(f.indirect_function_table.getIndex(i).?));
    }

    fn fromIpNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) IndirectFunctionTableIndex {
        return fromOutputFunctionIndex(&wasm.flush_buffer, .fromIpNav(wasm, nav_index));
    }

    fn toAbi(i: IndirectFunctionTableIndex) u32 {
        return if (i == .null) 0 else @backingInt(i) + 1;
    }

    fn isUndefinedWeak(wasm: *const Wasm, name: String) bool {
        const import = wasm.object_function_imports.getPtr(name) orelse return false;
        return import.resolution.unpack(wasm) == .undefined_weak;
    }
};

const SymbolTableOffsets = struct {
    function: u32,
    data: u32,
    global: u32,
    section: u32,
    event: u32,
    table: u32,
};

const no_offset = std.math.maxInt(u32);

const CustomSection = struct {
    size: u32,
    /// Counted among all sections of the output.
    section_index: u32,
    /// Range in `custom_relocs`.
    relocs_off: u32,
    relocs_len: u32,
};

const FunctionExportSymbol = struct {
    function_index: Wasm.FunctionIndex,
    flags: Wasm.SymbolFlags,
};

const DataExportSymbol = struct {
    resolution: Wasm.ObjectDataImport.Resolution,
    flags: Wasm.SymbolFlags,
};

const Relocation = struct {
    tag: Object.RelocationType,
    offset: u32,
    pointee: Pointee,
    addend: i32,
    /// Whether a global relocation is for a global, or for the one that holds the address of a symbol.
    global_kind: enum { global, got_data, got_function } = .global,

    const Pointee = union {
        data: DataSymbolIndex,
        type_index: FuncTypeIndex,
        /// Index into `custom_sections`.
        section: u32,
        function: FunctionSymbolIndex,
        global: Wasm.GlobalIndex,
        table: Wasm.TableIndex,
        event: Wasm.OutputTagIndex,
    };
};

const DataSegmentGroup = struct {
    first_segment: Wasm.DataSegmentId,
    end_addr: u32,
};

pub fn clear(f: *Flush) void {
    f.data_segments.clearRetainingCapacity();
    f.data_segment_groups.clearRetainingCapacity();
    f.binary_bytes.clearRetainingCapacity();
    f.intrinsic_function_imports.clearRetainingCapacity();
    f.function_export_symbols.clearRetainingCapacity();
    f.data_exports.clearRetainingCapacity();
    f.indirect_function_table.clearRetainingCapacity();
    f.sorted_init_funcs.clearRetainingCapacity();
    f.func_types.clearRetainingCapacity();
    f.enum_tag_name_table.clearRetainingCapacity();
    f.code_relocs.clearRetainingCapacity();
    f.data_relocs.clearRetainingCapacity();
    f.custom_relocs.clearRetainingCapacity();
    f.function_offsets.clearRetainingCapacity();
    f.custom_sections.clearRetainingCapacity();
    f.custom_section_offsets.clearRetainingCapacity();
    f.debug.clear();
    f.exported_data.clearRetainingCapacity();
    f.exported_linker_data.clearRetainingCapacity();
    f.command_exports.clearRetainingCapacity();
    f.memory_layout_finished = false;
    f.virtual_addrs = undefined;
}

pub fn deinit(f: *Flush, gpa: Allocator) void {
    f.data_segments.deinit(gpa);
    f.data_segment_groups.deinit(gpa);
    f.binary_bytes.deinit(gpa);
    f.missing_exports.deinit(gpa);
    f.function_imports.deinit(gpa);
    f.intrinsic_function_imports.deinit(gpa);
    f.function_export_symbols.deinit(gpa);
    f.global_imports.deinit(gpa);
    f.data_imports.deinit(gpa);
    f.data_exports.deinit(gpa);
    f.indirect_function_table.deinit(gpa);
    f.sorted_init_funcs.deinit(gpa);
    f.func_types.deinit(gpa);
    f.enum_tag_name_table.deinit(gpa);
    f.code_relocs.deinit(gpa);
    f.data_relocs.deinit(gpa);
    f.custom_relocs.deinit(gpa);
    f.function_offsets.deinit(gpa);
    f.custom_sections.deinit(gpa);
    f.custom_section_offsets.deinit(gpa);
    f.debug.deinit(gpa);
    f.exported_data.deinit(gpa);
    f.exported_linker_data.deinit(gpa);
    f.command_exports.deinit(gpa);
    f.* = undefined;
}

pub fn finish(f: *Flush, wasm: *Wasm) !void {
    const comp = wasm.base.comp;
    const io = comp.io;
    const shared_memory = comp.config.shared_memory;
    const diags = &comp.link_diags;
    const gpa = comp.gpa;
    const is_pic = wasm.isPic();
    const import_memory = comp.config.import_memory or is_pic;
    const export_memory = comp.config.export_memory and !is_pic;
    const target = &comp.root_mod.resolved_target.result;
    const is64 = switch (target.cpu.arch) {
        .wasm32 => false,
        .wasm64 => true,
        else => unreachable,
    };
    const is_obj = wasm.base.isRelocatable();
    const allow_undefined = is_obj or wasm.import_symbols or is_pic;
    const zcu_references = if (comp.zcu) |zcu| try zcu.resolveReferences() else null;

    const entry_name = if (wasm.entry_resolution.isNavOrUnresolved(wasm)) wasm.entry_name else .none;

    // Pointers to functions can also come from outside, so that no function here has to be in the table.
    var calls_pointers = false;

    if (comp.zcu) |zcu| {
        const ip: *const InternPool = &zcu.intern_pool; // No mutations allowed!
        // Who loads the module finds data by name only there.
        const export_data = is_pic and wasm.exportsAll();
        const function_imports_start = wasm.function_imports.entries.len;
        const global_imports_start = wasm.global_imports.entries.len;
        const data_imports_start = wasm.data_imports.entries.len;

        log.debug("total MIR instructions: {d}", .{wasm.mir_instructions.len});

        {
            var i = wasm.function_imports_len_prelink;
            while (i < f.function_imports.entries.len) {
                const symbol_name = f.function_imports.keys()[i];
                if (wasm.object_function_imports.getIndex(symbol_name)) |import_index_usize| {
                    const import_index: Wasm.FunctionImport.Index = @fromBackingInt(@intCast(import_index_usize));
                    try wasm.markFunctionImport(symbol_name, import_index.value(wasm), import_index);
                    if (import_index.value(wasm).resolution != .unresolved) {
                        f.function_imports.swapRemoveAt(i);
                        continue;
                    }
                    // An object needs it as well, and nothing has it so far.
                    f.function_imports.values()[i] = .fromObject(import_index, wasm);
                }
                i += 1;
            }
        }

        {
            var i = wasm.data_imports_len_prelink;
            while (i < f.data_imports.entries.len) {
                const symbol_name = f.data_imports.keys()[i];
                if (wasm.object_data_imports.getIndex(symbol_name)) |import_index_usize| {
                    const import_index: Wasm.ObjectDataImport.Index = @fromBackingInt(@intCast(import_index_usize));
                    try wasm.markDataImport(symbol_name, import_index.value(wasm), import_index);
                    if (import_index.value(wasm).resolution != .unresolved) {
                        f.data_imports.swapRemoveAt(i);
                        continue;
                    }
                    f.data_imports.values()[i] = .fromObject(import_index, wasm);
                }
                i += 1;
            }
        }

        if (wasm.error_name_table_ref_count > 0) {
            // Ensure Zcu error name structures are populated.
            const full_error_names = ip.global_error_set.getNamesFromMainThread();
            try wasm.error_name_offs.ensureTotalCapacity(gpa, full_error_names.len + 1);
            if (wasm.error_name_offs.items.len == 0) {
                // Dummy entry at index 0 to avoid a sub instruction at `@errorName` sites.
                wasm.error_name_offs.appendAssumeCapacity(0);
            }
            const new_error_names = full_error_names[wasm.error_name_offs.items.len - 1 ..];
            for (new_error_names) |error_name| {
                wasm.error_name_offs.appendAssumeCapacity(@intCast(wasm.error_name_bytes.items.len));
                const s: [:0]const u8 = error_name.toSlice(ip);
                try wasm.error_name_bytes.appendSlice(gpa, s[0 .. s.len + 1]);
            }
        }

        for (wasm.nav_exports.keys(), wasm.nav_exports.values()) |*nav_export, export_index| {
            if (ip.isFunctionType(ip.getNav(nav_export.nav_index).resolved.?.type)) {
                log.debug("flush export '{s}' nav={d}", .{ nav_export.name.slice(wasm), nav_export.nav_index });
                const function_index = Wasm.FunctionIndex.fromIpNav(wasm, nav_export.nav_index).?;
                const explicit = f.missing_exports.swapRemove(nav_export.name);
                const opts = export_index.ptr(zcu).opts;
                const is_hidden = !explicit and switch (opts.visibility) {
                    .hidden => true,
                    .default, .protected => false,
                };
                if (is_obj) try f.function_export_symbols.put(gpa, nav_export.name, .{
                    .function_index = function_index,
                    .flags = .{
                        .binding = switch (opts.linkage) {
                            .strong => .strong,
                            .weak => .weak,
                        },
                        .visibility_hidden = is_hidden,
                        .exported = !is_hidden,
                    },
                });
                if (is_hidden) {
                    try wasm.hidden_function_exports.put(gpa, nav_export.name, function_index);
                } else {
                    try wasm.function_exports.put(gpa, nav_export.name, function_index);
                }
                _ = f.function_imports.swapRemove(nav_export.name);

                if (nav_export.name.toOptional() == entry_name)
                    wasm.entry_resolution = .fromIpNav(wasm, nav_export.nav_index);
            } else {
                // data exports are linker symbols
                // explicit exports become address globals
                const explicit = f.missing_exports.swapRemove(nav_export.name);
                const opts = export_index.ptr(zcu).opts;
                try f.data_exports.put(gpa, nav_export.name, .{
                    .resolution = .fromIpNav(wasm, nav_export.nav_index),
                    .flags = if (is_obj) .{
                        .binding = switch (opts.linkage) {
                            .strong => .strong,
                            .weak => .weak,
                        },
                        .visibility_hidden = !explicit and switch (opts.visibility) {
                            .default => false,
                            .hidden => true,
                            .protected => false,
                        },
                        .exported = explicit,
                        .tls = ip.getNav(nav_export.nav_index).resolved.?.@"threadlocal",
                    } else .{ .exported = explicit or (export_data and opts.visibility != .hidden) },
                });
                _ = f.data_imports.swapRemove(nav_export.name);
            }
        }
        // handle exported values without navs
        for (wasm.uav_exports.keys(), wasm.uav_exports.values()) |uav_export, export_index| {
            assert(!ip.isFunctionType(ip.typeOf(uav_export.uav_index)));
            const explicit = f.missing_exports.swapRemove(uav_export.name);
            const opts = export_index.ptr(zcu).opts;
            try f.data_exports.put(gpa, uav_export.name, .{
                .resolution = .fromIpIndex(wasm, uav_export.uav_index),
                .flags = if (is_obj) .{
                    .binding = switch (opts.linkage) {
                        .strong => .strong,
                        .weak => .weak,
                    },
                    .visibility_hidden = !explicit and switch (opts.visibility) {
                        .default => false,
                        .hidden => true,
                        .protected => false,
                    },
                    .exported = explicit,
                } else .{ .exported = explicit or (export_data and opts.visibility != .hidden) },
            });
            _ = f.data_imports.swapRemove(uav_export.name);
        }

        // Detect any intrinsics that were called; they need to have dependencies on the symbols marked.
        // Likewise detect `@tagName` calls so those functions can be included in the output and synthesized.
        for (wasm.mir_instructions.items(.tag), wasm.mir_instructions.items(.data)) |tag, *data| switch (tag) {
            .call_intrinsic, .return_call_intrinsic => {
                const symbol_name = try wasm.internString(@tagName(data.intrinsic));
                if (Wasm.FunctionIndex.fromSymbolName(wasm, symbol_name) == null and
                    !f.function_imports.contains(symbol_name))
                {
                    if (wasm.object_function_imports.getIndex(symbol_name)) |object_import_index| {
                        const i: Wasm.FunctionImport.Index = @fromBackingInt(@intCast(object_import_index));
                        try wasm.markFunctionImport(symbol_name, i.value(wasm), i);
                        if (Wasm.FunctionIndex.fromSymbolName(wasm, symbol_name) == null) {
                            try f.function_imports.put(gpa, symbol_name, .fromObject(i, wasm));
                        }
                    } else if (is_obj) {
                        const gop = try f.intrinsic_function_imports.getOrPut(gpa, symbol_name);
                        if (!gop.found_existing) gop.value_ptr.* = try wasm.intrinsicFunctionType(data.intrinsic);
                    } else {
                        return diags.fail("missing compiler runtime intrinsic '{t}' (undefined linker symbol)", .{
                            data.intrinsic,
                        });
                    }
                }
            },
            .nav_tls_addr => if (is_obj) {
                const gop = try f.global_imports.getOrPut(gpa, wasm.preloaded_strings.__tls_base);
                if (!gop.found_existing) gop.value_ptr.* = .__tls_base;
            },
            .call_indirect, .return_call_indirect => {
                calls_pointers = true;
                const fn_info = zcu.typeToFunc(.fromInterned(data.ip_index)).?;
                const type_index = wasm.getExistingFunctionType(
                    fn_info.cc,
                    fn_info.param_types.get(ip),
                    .fromInterned(fn_info.return_type),
                    fn_info.is_var_args,
                    target,
                ).?;
                try f.func_types.put(gpa, type_index, {});
            },
            .call_tag_index => {
                assert(ip.indexToKey(data.ip_index) == .enum_type);
                const gop = try wasm.zcu_funcs.getOrPut(gpa, data.ip_index);
                if (!gop.found_existing) {
                    const int_tag_ty = Zcu.Type.fromInterned(data.ip_index).backingIntType(zcu);
                    gop.value_ptr.* = .{ .tag_name = .{
                        .symbol_name = try wasm.internStringFmt("__zig_tag_index_{d}", .{data.ip_index}),
                        .type_index = try wasm.internFunctionType(.auto, &.{int_tag_ty.ip_index}, .u32, false, target),
                    } };
                }
                try wasm.functions.put(gpa, .fromZcuFunc(wasm, @fromBackingInt(@intCast(gop.index))), {});
            },
            .enum_tag_name_table_ref => {
                assert(ip.indexToKey(data.ip_index) == .enum_type);
                const gop = try f.enum_tag_name_table.getOrPut(gpa, data.ip_index);
                if (!gop.found_existing) {
                    wasm.tag_name_table_ref_count += 1;
                    gop.value_ptr.* = @intCast(wasm.tag_name_offs.items.len);
                    const tag_names = ip.loadEnumType(data.ip_index).field_names;
                    for (tag_names.get(ip)) |tag_name| {
                        const slice = tag_name.toSlice(ip);
                        try wasm.tag_name_offs.append(gpa, @intCast(wasm.tag_name_bytes.items.len));
                        try wasm.tag_name_bytes.appendSlice(gpa, slice[0 .. slice.len + 1]);
                    }
                }
            },
            else => continue,
        };

        // marking above may discover additional imports
        try f.function_imports.ensureUnusedCapacity(gpa, wasm.function_imports.entries.len - function_imports_start);
        for (
            wasm.function_imports.keys()[function_imports_start..],
            wasm.function_imports.values()[function_imports_start..],
        ) |name, id| {
            if (!f.function_imports.contains(name) and Wasm.FunctionIndex.fromSymbolName(wasm, name) == null) {
                f.function_imports.putAssumeCapacity(name, id);
            }
        }

        try f.global_imports.ensureUnusedCapacity(gpa, wasm.global_imports.entries.len - global_imports_start);
        for (
            wasm.global_imports.keys()[global_imports_start..],
            wasm.global_imports.values()[global_imports_start..],
        ) |name, id| {
            if (!f.global_imports.contains(name)) f.global_imports.putAssumeCapacity(name, id);
        }

        try f.data_imports.ensureUnusedCapacity(gpa, wasm.data_imports.entries.len - data_imports_start);
        for (
            wasm.data_imports.keys()[data_imports_start..],
            wasm.data_imports.values()[data_imports_start..],
        ) |name, id| {
            if (!f.data_imports.contains(name) and !f.data_exports.contains(name)) {
                f.data_imports.putAssumeCapacity(name, id);
            }
        }

        if (is_pic) try resolvePicAddresses(f, wasm);
    }

    if (!is_obj) try defineLinkerSymbols(f, wasm);

    for (f.missing_exports.keys()) |exp_name| {
        diags.addError("manually specified export name '{s}' undefined", .{exp_name.slice(wasm)});
    }

    if (entry_name.unwrap()) |name| {
        if (wasm.entry_resolution == .unresolved) {
            var err = try diags.addErrorWithNotes(1);
            try err.addMsg("entry symbol '{s}' missing", .{name.slice(wasm)});
            err.addNote("'-fno-entry' suppresses this error", .{});
        }
    }

    if (!is_obj and !is_pic) try resolveUndefinedWeak(f, wasm);

    if (!allow_undefined) {
        for (f.function_imports.keys(), f.function_imports.values()) |name, function_import_id| {
            if (function_import_id.undefinedAllowed(wasm)) continue;
            const src_loc = function_import_id.sourceLocation(wasm);
            src_loc.addError(wasm, "undefined function: {s}", .{name.slice(wasm)});
        }
        for (f.global_imports.keys(), f.global_imports.values()) |name, global_import_id| {
            const src_loc = global_import_id.sourceLocation(wasm);
            src_loc.addError(wasm, "undefined global: {s}", .{name.slice(wasm)});
        }
        for (wasm.table_imports.keys(), wasm.table_imports.values()) |name, table_import_id| {
            if (wasm.import_table and name == wasm.preloaded_strings.__indirect_function_table) continue;
            const src_loc = table_import_id.value(wasm).source_location;
            src_loc.addError(wasm, "undefined table: {s}", .{name.slice(wasm)});
        }
        for (wasm.tag_imports.keys()) |name| {
            const src_loc = wasm.object_tag_imports.getPtr(name).?.source_location;
            src_loc.addError(wasm, "undefined exception tag: {s}", .{name.slice(wasm)});
        }
        for (f.data_imports.keys(), f.data_imports.values()) |name, data_import_id| {
            const src_loc = data_import_id.sourceLocation(wasm);
            src_loc.addError(wasm, "undefined data: {s}", .{name.slice(wasm)});
        }
    }

    if (diags.hasErrors()) return error.AlreadyReported;

    // Merge indirect function tables.
    try f.indirect_function_table.ensureUnusedCapacity(gpa, wasm.zcu_indirect_function_set.entries.len +
        wasm.object_indirect_function_import_set.entries.len + wasm.object_indirect_function_set.entries.len);
    // This one goes first so the indexes can be stable for MIR lowering.
    for (wasm.zcu_indirect_function_set.keys()) |nav_index| {
        if (is_pic and importedAddress(wasm, nav_index) != null) continue;
        f.indirect_function_table.putAssumeCapacity(.fromIpNav(wasm, nav_index), {});
    }
    for (wasm.object_indirect_function_import_set.keys()) |symbol_name| {
        if (IndirectFunctionTableIndex.isUndefinedWeak(wasm, symbol_name)) continue;
        f.indirect_function_table.putAssumeCapacity(.fromSymbolName(wasm, symbol_name), {});
    }
    for (wasm.object_indirect_function_set.keys()) |object_function_index|
        f.indirect_function_table.putAssumeCapacity(.fromObjectFunctionHandlingWeak(wasm, object_function_index), {});

    try f.sorted_init_funcs.ensureUnusedCapacity(gpa, wasm.object_init_funcs.items.len);
    for (wasm.object_init_funcs.items) |init_func| {
        const func = init_func.function_index.ptr(wasm);
        if (!func.object_index.ptr(wasm).is_included) continue;
        f.sorted_init_funcs.appendAssumeCapacity(init_func);
    }
    if (f.sorted_init_funcs.items.len > 0) {
        // Sig has no constructors so these are only for object file inputs.
        mem.sortUnstable(Wasm.InitFunc, f.sorted_init_funcs.items, {}, Wasm.InitFunc.lessThan);
        if (!is_obj) {
            const is_called = wasm.functions.contains(.__wasm_call_ctors);
            try wasm.functions.ensureUnusedCapacity(gpa, 1);
            try wasm.addFunction(.__wasm_call_ctors, &.{}, &.{});
            if (!is_called and !is_pic) try addCommandExports(f, wasm);
        }
        // The one who loads a library calls it.
        if (is_pic and wasm.base.isDynLib()) try exportSynthetic(wasm, .__wasm_call_ctors);
    }

    if (is_obj) {
        try wasm.datas.ensureUnusedCapacity(gpa, wasm.uavs_obj.entries.len + wasm.navs_obj.entries.len + 4);
        for (0..wasm.uavs_obj.entries.len) |i| wasm.datas.putAssumeCapacity(
            .pack(wasm, .{ .uav_obj = @fromBackingInt(@intCast(i)) }),
            {},
        );
        for (0..wasm.navs_obj.entries.len) |i| wasm.datas.putAssumeCapacity(
            .pack(wasm, .{ .nav_obj = @fromBackingInt(@intCast(i)) }),
            {},
        );
        if (wasm.error_name_table_ref_count > 0) {
            wasm.datas.putAssumeCapacity(.__zig_error_names, {});
            wasm.datas.putAssumeCapacity(.__zig_error_name_table, {});
        }
        if (wasm.tag_name_table_ref_count > 0) {
            wasm.datas.putAssumeCapacity(.__zig_tag_names, {});
            wasm.datas.putAssumeCapacity(.__zig_tag_name_table, {});
        }
    }

    // Merge and order the data segments. Depends on garbage collection so that
    // unused segments can be omitted.
    try f.data_segments.ensureUnusedCapacity(gpa, wasm.data_segments.entries.len +
        wasm.uavs_obj.entries.len + wasm.navs_obj.entries.len +
        wasm.uavs_exe.entries.len + wasm.navs_exe.entries.len + 4);
    if (is_obj) assert(wasm.uavs_exe.entries.len == 0);
    if (is_obj) assert(wasm.navs_exe.entries.len == 0);
    if (!is_obj) assert(wasm.uavs_obj.entries.len == 0);
    if (!is_obj) assert(wasm.navs_obj.entries.len == 0);
    for (0..wasm.uavs_obj.entries.len) |uavs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .uav_obj = @fromBackingInt(@intCast(uavs_index)),
    }), @as(u32, undefined));
    for (0..wasm.navs_obj.entries.len) |navs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .nav_obj = @fromBackingInt(@intCast(navs_index)),
    }), @as(u32, undefined));
    for (0..wasm.uavs_exe.entries.len) |uavs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .uav_exe = @fromBackingInt(@intCast(uavs_index)),
    }), @as(u32, undefined));
    for (0..wasm.navs_exe.entries.len) |navs_index| f.data_segments.putAssumeCapacityNoClobber(.pack(wasm, .{
        .nav_exe = @fromBackingInt(@intCast(navs_index)),
    }), @as(u32, undefined));
    if (wasm.error_name_table_ref_count > 0) {
        f.data_segments.putAssumeCapacity(.__zig_error_names, @as(u32, undefined));
        f.data_segments.putAssumeCapacity(.__zig_error_name_table, @as(u32, undefined));
    }
    if (wasm.tag_name_table_ref_count > 0) {
        f.data_segments.putAssumeCapacity(.__zig_tag_names, @as(u32, undefined));
        f.data_segments.putAssumeCapacity(.__zig_tag_name_table, @as(u32, undefined));
    }
    for (wasm.data_segments.keys()) |data_id| f.data_segments.putAssumeCapacity(data_id, @as(u32, undefined));

    try wasm.functions.ensureUnusedCapacity(gpa, 5);

    // Passive segments are used to avoid memory being reinitialized on each
    // thread's instantiation. These passive segments are initialized and
    // dropped in __wasm_init_memory, which is registered as the start function
    // We also initialize bss segments (using memory.fill) as part of this
    // function.
    if (!is_obj and shared_memory and !wasm.any_passive_inits) {
        // Even if all of it is zero, the first thread needs its `__tls_base`.
        for (f.data_segments.keys()) |segment_id| {
            if (segment_id.isTls(wasm)) {
                wasm.any_passive_inits = true;
                break;
            }
        }
    }
    if (!is_obj and wasm.any_passive_inits) {
        try wasm.addFunction(.__wasm_init_memory, &.{}, &.{});
    }

    try wasm.tables.ensureUnusedCapacity(gpa, 1);

    if (f.indirect_function_table.entries.len > 0 or calls_pointers or
        ((wasm.export_table or wasm.import_table) and !is_obj))
    {
        if (is_obj or wasm.import_table or is_pic) {
            const name = wasm.preloaded_strings.__indirect_function_table;
            const gop = try wasm.object_table_imports.getOrPut(gpa, name);
            if (!gop.found_existing) gop.value_ptr.* = .{
                .flags = .{
                    .undefined = true,
                    .no_strip = true,
                },
                .module_name = wasm.preloaded_strings.env,
                .name = name,
                .source_location = .zig_object_nofile,
                .resolution = .unresolved,
                .limits_min = 1,
                .limits_max = 0,
            };
            const import_index: Wasm.TableImport.Index = @fromBackingInt(@intCast(gop.index));
            try wasm.markTableImport(name, gop.value_ptr, import_index);
            if (!is_obj) {
                // What the host has to bring: room for the null pointer and every function.
                gop.value_ptr.limits_min = @intCast(f.indirect_function_table.entries.len + @intFromBool(!is_pic));
                gop.value_ptr.flags.limits_has_max = false;
            }
        } else {
            wasm.tables.putAssumeCapacity(.__indirect_function_table, {});
        }
    }
    if (!is_obj and comp.zcu != null) try orderTables(wasm);

    if (wasm.base.print_gc_sections and wasm.base.gc_sections and !is_obj) {
        printGcSections(wasm) catch return diags.fail("cannot write the --print-gc-sections listing", .{});
    }

    // Sort order:
    // 0. Segment category (tls, data, zero)
    // 1. Segment name prefix
    // 2. Segment alignment
    // 3. Reference count, descending (optimize for LEB encoding)
    // 4. Segment name suffix
    // 5. Segment ID interpreted as an integer (for determinism)
    //
    // TLS segments are intended to be merged with each other, and segments
    // with a common prefix name are intended to be merged with each other.
    // Sorting ensures the segments intended to be merged will be adjacent.
    //
    // Each Zcu Nav and Cau has an independent data segment ID in this logic.
    // For the purposes of sorting, they are implicitly all named ".data".
    const Sort = struct {
        wasm: *const Wasm,
        segments: []const Wasm.DataSegmentId,
        pub fn lessThan(ctx: @This(), lhs: usize, rhs: usize) bool {
            const lhs_segment = ctx.segments[lhs];
            const rhs_segment = ctx.segments[rhs];
            const lhs_category = @backingInt(lhs_segment.category(ctx.wasm));
            const rhs_category = @backingInt(rhs_segment.category(ctx.wasm));
            switch (std.math.order(lhs_category, rhs_category)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            const lhs_segment_name = lhs_segment.name(ctx.wasm);
            const rhs_segment_name = rhs_segment.name(ctx.wasm);
            const lhs_prefix, const lhs_suffix = splitSegmentName(lhs_segment_name);
            const rhs_prefix, const rhs_suffix = splitSegmentName(rhs_segment_name);
            switch (mem.order(u8, lhs_prefix, rhs_prefix)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            const lhs_alignment = lhs_segment.alignment(ctx.wasm);
            const rhs_alignment = rhs_segment.alignment(ctx.wasm);
            switch (lhs_alignment.order(rhs_alignment)) {
                .lt => return false,
                .gt => return true,
                .eq => {},
            }
            switch (std.math.order(lhs_segment.refCount(ctx.wasm), rhs_segment.refCount(ctx.wasm))) {
                .lt => return false,
                .gt => return true,
                .eq => {},
            }
            switch (mem.order(u8, lhs_suffix, rhs_suffix)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            return @backingInt(lhs_segment) < @backingInt(rhs_segment);
        }
    };
    f.data_segments.sortUnstable(@as(Sort, .{
        .wasm = wasm,
        .segments = f.data_segments.keys(),
    }));

    const page_size = std.wasm.page_size; // 64kb
    const stack_alignment: Alignment = .@"16"; // wasm's stack alignment as specified by tool-convention
    const heap_alignment: Alignment = .@"16"; // wasm's heap alignment as specified by tool-convention
    const pointer_alignment: Alignment = .@"4";
    // Always place the stack at the start by default unless the user specified the global-base flag.
    const place_stack_first, var memory_ptr: u64 = if (is_obj)
        .{ false, 0 } // the final link decides
    else if (is_pic)
        .{ false, 0 } // relative to `__memory_base`, and the stack is that of the program
    else if (wasm.global_base) |base| .{ false, base } else .{ true, 0 };

    const virtual_addrs = &f.virtual_addrs;
    virtual_addrs.* = .{
        .global_base = undefined,
        .stack_low = undefined,
        .stack_pointer = undefined,
        .data_end = undefined,
        .heap_base = undefined,
        .heap_end = undefined,
        .wasm_first_page_end = page_size,
        .tls_base = null,
        .tls_start = null,
        .tls_align = .none,
        .tls_size = null,
        .init_memory_flag = null,
        .bss = null,
    };

    if (!is_obj and !is_pic and !stack_alignment.check(wasm.base.stack_size)) {
        return diags.fail("the stack size {d} is not {d}-byte aligned", .{
            wasm.base.stack_size, stack_alignment.toByteUnits().?,
        });
    }

    if (place_stack_first) {
        virtual_addrs.stack_low = @intCast(memory_ptr);
        memory_ptr +|= wasm.base.stack_size;
        try checkAddress(diags, memory_ptr);
        virtual_addrs.stack_pointer = @intCast(memory_ptr);
    }

    try checkAddress(diags, memory_ptr);
    const data_vaddr: u32 = @intCast(memory_ptr);
    virtual_addrs.global_base = data_vaddr;

    const segment_ids = f.data_segments.keys();
    const segment_vaddrs = f.data_segments.values();
    assert(f.data_segment_groups.items.len == 0);
    if (segment_ids.len > 0) {
        var seen_tls: enum { before, during, after } = .before;
        var category: Wasm.DataSegmentId.Category = undefined;
        var first_segment: Wasm.DataSegmentId = segment_ids[0];
        for (segment_ids, segment_vaddrs, 0..) |segment_id, *segment_vaddr, i| {
            const alignment = segment_id.alignment(wasm);
            category = segment_id.category(wasm);
            const start_addr = alignment.forward(memory_ptr);
            try checkAddress(diags, start_addr + segment_id.size(wasm));

            const want_new_segment = b: {
                if (is_obj) break :b i != 0;
                switch (seen_tls) {
                    .before => switch (category) {
                        .tls => {
                            virtual_addrs.tls_base = if (shared_memory) 0 else @intCast(start_addr);
                            virtual_addrs.tls_start = @intCast(start_addr);
                            virtual_addrs.tls_align = alignment;
                            seen_tls = .during;
                            break :b f.data_segment_groups.items.len > 0;
                        },
                        else => {},
                    },
                    .during => switch (category) {
                        .tls => {
                            virtual_addrs.tls_align = virtual_addrs.tls_align.maxStrict(alignment);
                            break :b false;
                        },
                        else => {
                            virtual_addrs.tls_size = @intCast(memory_ptr - virtual_addrs.tls_start.?);
                            seen_tls = .after;
                            break :b true;
                        },
                    },
                    .after => {},
                }
                break :b i >= 1 and !wantSegmentMerge(wasm, segment_ids[i - 1], segment_id, category);
            };
            // Without other ways to compute an address, there can be one at `__memory_base` only.
            if (want_new_segment and !is_pic) {
                log.debug("new segment group at 0x{x} {} {s} {}", .{ start_addr, segment_id, segment_id.name(wasm), category });
                try f.data_segment_groups.append(gpa, .{
                    .end_addr = @intCast(memory_ptr),
                    .first_segment = first_segment,
                });
                first_segment = segment_id;
            }

            const size = segment_id.size(wasm);
            segment_vaddr.* = @intCast(start_addr);
            log.debug("0x{x} {d} {s}", .{ start_addr, @backingInt(segment_id), segment_id.name(wasm) });
            memory_ptr = start_addr + size;
        }
        const last_is_emitted = if (is_pic) memory_ptr > 0 else is_obj or category != .zero;
        if (last_is_emitted) try f.data_segment_groups.append(gpa, .{
            .first_segment = first_segment,
            .end_addr = @intCast(memory_ptr),
        });
        if (category == .tls and seen_tls == .during) {
            virtual_addrs.tls_size = @intCast(memory_ptr - virtual_addrs.tls_start.?);
        }
        if (!is_obj and !is_pic and category == .zero) virtual_addrs.bss = .{
            .start = f.data_segments.get(first_segment).?,
            .end = @intCast(memory_ptr),
        };
    }

    if (shared_memory and wasm.any_passive_inits) {
        memory_ptr = pointer_alignment.forward(memory_ptr);
        try checkAddress(diags, memory_ptr + 4);
        virtual_addrs.init_memory_flag = @intCast(memory_ptr);
        memory_ptr += 4;
    }

    virtual_addrs.data_end = @intCast(memory_ptr);

    if (!place_stack_first and !is_obj and !is_pic) {
        memory_ptr = stack_alignment.forward(memory_ptr);
        try checkAddress(diags, memory_ptr +| wasm.base.stack_size);
        virtual_addrs.stack_low = @intCast(memory_ptr);
        memory_ptr += wasm.base.stack_size;
        virtual_addrs.stack_pointer = @intCast(memory_ptr);
    }

    memory_ptr = heap_alignment.forward(memory_ptr);
    try checkAddress(diags, memory_ptr);
    virtual_addrs.heap_base = @intCast(memory_ptr);

    if (wasm.initial_memory) |initial_memory| {
        if (!mem.isAlignedGeneric(u64, initial_memory, page_size)) {
            diags.addError("initial memory value {d} is not {d}-byte aligned", .{ initial_memory, page_size });
        }
        if (memory_ptr > initial_memory) {
            diags.addError("initial memory value {d} insufficient; minimum {d}", .{ initial_memory, memory_ptr });
        }
        if (initial_memory > std.math.maxInt(u32)) {
            diags.addError("initial memory value {d} exceeds 32-bit address space", .{initial_memory});
        }
        if (diags.hasErrors()) return error.AlreadyReported;
        memory_ptr = initial_memory;
    } else {
        memory_ptr = mem.alignForward(u64, memory_ptr, std.wasm.page_size);
        try checkAddress(diags, memory_ptr);
    }
    virtual_addrs.heap_end = @intCast(memory_ptr);

    // In case we do not import memory, but define it ourselves, set the
    // minimum amount of pages on the memory section.
    wasm.memories.limits.min = @intCast(memory_ptr / page_size);
    log.debug("total memory pages: {d}", .{wasm.memories.limits.min});

    if (wasm.max_memory) |max_memory| {
        if (!mem.isAlignedGeneric(u64, max_memory, page_size)) {
            diags.addError("maximum memory value {d} is not {d}-byte aligned", .{ max_memory, page_size });
        }
        if (memory_ptr > max_memory) {
            diags.addError("maximum memory value {d} insufficient; minimum {d}", .{ max_memory, memory_ptr });
        }
        if (!is64 and max_memory > 1 << 32) {
            diags.addError("maximum memory value {d} exceeds 32-bit address space", .{max_memory});
        }
        if (diags.hasErrors()) return error.AlreadyReported;
        wasm.memories.limits.max = @intCast(max_memory / page_size);
        wasm.memories.limits.flags.has_max = true;
        log.debug("maximum memory pages: {d}", .{wasm.memories.limits.max});
    } else if (shared_memory) {
        // A shared memory must have a maximum; without one from the user it is the address space.
        wasm.memories.limits.max = (1 << 32) / page_size;
        wasm.memories.limits.flags.has_max = true;
    } else {
        wasm.memories.limits.max = 0;
        wasm.memories.limits.flags.has_max = false;
    }
    if (shared_memory) wasm.memories.limits.flags.is_shared = true;
    wasm.memories.limits.flags.is_64 = is64;
    f.memory_layout_finished = true;

    var any_tls_got = false;
    if (!is_obj and shared_memory) for (wasm.globals.keys()) |global| switch (global.unpack(wasm)) {
        .got => |i| any_tls_got = any_tls_got or i.isTls(wasm),
        else => {},
    };

    // When we have TLS GOT entries and shared memory is enabled, we must
    // perform runtime relocations or else we don't create the function.
    if (!is_obj and shared_memory and virtual_addrs.tls_base != null) {
        if (any_tls_got) try wasm.addFunction(.__wasm_apply_global_tls_relocs, &.{}, &.{});
        try wasm.addFunction(.__wasm_init_tls, &.{wasm.pointerValtype()}, &.{});
        try wasm.globals.ensureUnusedCapacity(gpa, 3);
        wasm.globals.putAssumeCapacity(.__tls_base, {});
        wasm.globals.putAssumeCapacity(.__tls_size, {});
        wasm.globals.putAssumeCapacity(.__tls_align, {});
    }

    if (is_pic) {
        const has_addresses = for (wasm.globals.keys()) |global| {
            if (isRelocatedGlobal(wasm, global)) break true;
        } else false;
        if (has_addresses) try wasm.addFunction(.__wasm_apply_global_relocs, &.{}, &.{});
        if (hasDataRelocs(f, wasm)) {
            try wasm.addFunction(.__wasm_apply_data_relocs, &.{}, &.{});
            try exportSynthetic(wasm, .__wasm_apply_data_relocs);
        }
    }

    if (!is_obj) try collectExportedData(f, wasm);

    var section_index: u32 = 0;
    // Index of the code section. Used to tell relocation table where the section lives.
    var code_section_index: ?u32 = null;
    // Index of the data section. Used to tell relocation table where the section lives.
    var data_section_index: ?u32 = null;

    const binary_bytes = &f.binary_bytes;
    assert(binary_bytes.items.len == 0);

    try binary_bytes.appendSlice(gpa, &std.wasm.magic ++ &std.wasm.version);
    assert(binary_bytes.items.len == 8);

    if (is_pic) try emitDylinkSection(f, wasm, binary_bytes);

    // Type section.
    for (f.function_imports.values()) |id| {
        try f.func_types.put(gpa, id.functionType(wasm), {});
    }
    for (f.intrinsic_function_imports.values()) |type_index| {
        try f.func_types.put(gpa, type_index, {});
    }
    for (wasm.functions.keys()) |function| {
        try f.func_types.put(gpa, function.typeIndex(wasm), {});
    }
    for (wasm.tag_imports.keys()) |name| {
        try f.func_types.put(gpa, wasm.object_tag_imports.getPtr(name).?.type, {});
    }
    for (wasm.tags.keys()) |tag| {
        try f.func_types.put(gpa, tag.ptr(wasm).type_index, {});
    }
    if (f.func_types.entries.len != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        for (f.func_types.keys()) |func_type_index| {
            const func_type = func_type_index.ptr(wasm);
            try appendLeb128(gpa, binary_bytes, std.wasm.function_type);
            const params = func_type.params.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(params.len)));
            for (params) |param_ty| {
                try appendLeb128(gpa, binary_bytes, @backingInt(param_ty));
            }
            const returns = func_type.returns.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(returns.len)));
            for (returns) |ret_ty| {
                try appendLeb128(gpa, binary_bytes, @backingInt(ret_ty));
            }
        }
        replaceVecSectionHeader(binary_bytes, header_offset, .type, @intCast(f.func_types.entries.len));
        section_index += 1;
    }

    if (!is_obj) {
        // TODO: sort function_imports by ref count descending for optimal LEB encodings
        // TODO: sort   global_imports by ref count descending for optimal LEB encodings
        // TODO: sort output functions by ref count descending for optimal LEB encodings
    }

    // Import section
    {
        var total_imports: usize = 0;
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        for (f.function_imports.values()) |id| {
            const module_name = (id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = id.importName(wasm).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            const type_index: FuncTypeIndex = .fromTypeIndex(id.functionType(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(type_index));
        }
        total_imports += f.function_imports.entries.len;

        for (f.intrinsic_function_imports.keys(), f.intrinsic_function_imports.values()) |name_string, type_index| {
            const module_name = wasm.preloaded_strings.env.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = name_string.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            try appendLeb128(gpa, binary_bytes, @backingInt(FuncTypeIndex.fromTypeIndex(type_index, f)));
        }
        total_imports += f.intrinsic_function_imports.entries.len;

        for (wasm.table_imports.values()) |id| {
            const table_import = id.value(wasm);
            const module_name = table_import.module_name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = table_import.name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.table));
            try appendLeb128(gpa, binary_bytes, @backingInt(@as(std.wasm.RefType, table_import.flags.ref_type.to())));
            var limits = table_import.limits();
            limits.flags.is_64 = is64 and table_import.name == wasm.preloaded_strings.__indirect_function_table;
            try emitLimits(gpa, binary_bytes, limits);
        }
        total_imports += wasm.table_imports.entries.len;

        if (import_memory) {
            const name = if (is_obj) wasm.preloaded_strings.__linear_memory else wasm.preloaded_strings.memory;
            try emitMemoryImport(wasm, binary_bytes, name, &.{
                // TODO the import_memory option needs to specify from which module
                .module_name = wasm.object_host_name.unwrap() orelse wasm.preloaded_strings.env,
                .limits_min = wasm.memories.limits.min,
                .limits_max = wasm.memories.limits.max,
                .limits_has_max = wasm.memories.limits.flags.has_max,
                .limits_is_shared = wasm.memories.limits.flags.is_shared,
                .source_location = .none,
            }, is64);
            total_imports += 1;
        }

        for (f.global_imports.values()) |id| {
            const module_name = (id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
            try binary_bytes.appendSlice(gpa, module_name);

            const name = id.importName(wasm).slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);

            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.global));
            const global_type = id.globalType(wasm);
            try appendLeb128(gpa, binary_bytes, @backingInt(@as(std.wasm.Valtype, global_type.valtype)));
            try binary_bytes.append(gpa, @intFromBool(global_type.mutable));
        }
        total_imports += f.global_imports.entries.len;

        for (wasm.tag_imports.keys()) |symbol_name| {
            const import = wasm.object_tag_imports.getPtr(symbol_name).?;
            const module_name = import.module_name.unwrap() orelse wasm.preloaded_strings.env;
            try appendString(gpa, binary_bytes, module_name.slice(wasm));
            try appendString(gpa, binary_bytes, import.name.slice(wasm));
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.tag));
            try binary_bytes.append(gpa, 0); // the attribute: an exception
            try appendLeb128(gpa, binary_bytes, @backingInt(FuncTypeIndex.fromTypeIndex(import.type, f)));
        }
        total_imports += wasm.tag_imports.entries.len;

        if (total_imports > 0) {
            replaceVecSectionHeader(binary_bytes, header_offset, .import, @intCast(total_imports));
            section_index += 1;
        } else {
            binary_bytes.shrinkRetainingCapacity(header_offset);
        }
    }

    // Function section
    if (wasm.functions.count() != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        for (wasm.functions.keys()) |function| {
            const index: FuncTypeIndex = .fromTypeIndex(function.typeIndex(wasm), f);
            try appendLeb128(gpa, binary_bytes, @backingInt(index));
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .function, @intCast(wasm.functions.count()));
        section_index += 1;
    }

    // Table section
    if (wasm.tables.entries.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        for (wasm.tables.keys()) |table| {
            try appendLeb128(gpa, binary_bytes, @backingInt(@as(std.wasm.RefType, table.refType(wasm))));
            try emitLimits(gpa, binary_bytes, table.limits(wasm));
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .table, @intCast(wasm.tables.entries.len));
        section_index += 1;
    }

    // Memory section. wasm currently only supports 1 linear memory segment.
    if (!import_memory) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        try emitLimits(gpa, binary_bytes, wasm.memories.limits);
        replaceVecSectionHeader(binary_bytes, header_offset, .memory, 1);
        section_index += 1;
    }

    // Tag section.
    if (wasm.tags.entries.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        for (wasm.tags.keys()) |tag| {
            try binary_bytes.append(gpa, 0); // the attribute: an exception
            const type_index: FuncTypeIndex = .fromTypeIndex(tag.ptr(wasm).type_index, f);
            try appendLeb128(gpa, binary_bytes, @backingInt(type_index));
        }
        replaceVecSectionHeader(binary_bytes, header_offset, .tag, @intCast(wasm.tags.entries.len));
        section_index += 1;
    }

    // Global section.
    const globals_len: u32 = @intCast(wasm.globals.entries.len + f.exported_data.items.len);
    if (globals_len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        for (wasm.globals.keys()) |global_resolution| {
            switch (global_resolution.unpack(wasm)) {
                .unresolved => unreachable,
                .__heap_base => try appendGlobal(gpa, binary_bytes, 0, virtual_addrs.heap_base, is64),
                .__heap_end => try appendGlobal(gpa, binary_bytes, 0, virtual_addrs.heap_end, is64),
                .__stack_pointer => try appendGlobal(gpa, binary_bytes, 1, virtual_addrs.stack_pointer, is64),
                .__tls_align => try appendGlobal(gpa, binary_bytes, 0, @intCast(virtual_addrs.tls_align.toByteUnits() orelse 1), is64),
                .__tls_base => try appendGlobal(gpa, binary_bytes, 1, virtual_addrs.tls_base orelse 0, is64),
                .__tls_size => try appendGlobal(gpa, binary_bytes, 0, virtual_addrs.tls_size orelse 0, is64),
                .__memory_base => try appendGlobal(gpa, binary_bytes, 0, 0, is64),
                .__table_base => try appendGlobal(gpa, binary_bytes, 0, 1, is64),
                // A thread-local variable has the address that it has in the first thread.
                .got => |i| try appendGlobal(
                    gpa,
                    binary_bytes,
                    @intFromBool(is_pic or (shared_memory and i.isTls(wasm))),
                    gotValue(wasm, i),
                    is64,
                ),
                .object_global => |i| {
                    const global = i.ptr(wasm);
                    try binary_bytes.appendSlice(gpa, &.{
                        @backingInt(@as(std.wasm.Valtype, global.flags.global_type.valtype.to())),
                        @intFromBool(global.flags.global_type.mutable),
                    });
                    try emitExpr(wasm, binary_bytes, global.expr);
                },
                .uav_exe => |i| try appendGlobal(gpa, binary_bytes, 0, wasm.uavAddr(i.key(wasm).*), is64),
                .nav_exe => |i| try appendGlobal(gpa, binary_bytes, 0, wasm.navAddr(i.key(wasm).*), is64),
                .uav_obj, .nav_obj => unreachable,
            }
        }

        for (f.exported_data.items) |data| try appendGlobal(gpa, binary_bytes, 0, data.addr, is64);

        replaceVecSectionHeader(binary_bytes, header_offset, .global, globals_len);
        section_index += 1;
    }

    // Export section
    {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        var exports_len: usize = 0;

        for (wasm.function_exports.keys(), wasm.function_exports.values()) |exp_name, function_index| {
            const name = exp_name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            const func_index: Wasm.OutputFunctionIndex = if (f.command_exports.getIndex(exp_name)) |i|
                Wasm.OutputFunctionIndex.fromResolution(wasm, .pack(wasm, .{ .command_export = @fromBackingInt(@intCast(i)) })).?
            else
                .fromFunctionIndex(wasm, function_index);
            try appendLeb128(gpa, binary_bytes, @backingInt(func_index));
        }
        exports_len += wasm.function_exports.entries.len;

        // The name of the symbol is in the symbol table, the one for the host only here.
        if (is_obj) for (wasm.object_export_names.keys(), wasm.object_export_names.values()) |function, name| {
            const func_index = Wasm.OutputFunctionIndex.fromResolution(wasm, .fromObjectFunction(wasm, function)) orelse continue;
            try appendString(gpa, binary_bytes, name.slice(wasm));
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.function));
            try appendLeb128(gpa, binary_bytes, @backingInt(func_index));
            exports_len += 1;
        };

        if (wasm.export_table and !is_obj and wasm.tables.contains(.__indirect_function_table)) {
            try appendString(gpa, binary_bytes, "__indirect_function_table");
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.table));
            const index: Wasm.TableIndex = .fromResolution(wasm, .__indirect_function_table);
            try appendLeb128(gpa, binary_bytes, @backingInt(index));
            exports_len += 1;
        }

        if (!is_obj) for (wasm.object_table_imports.keys(), wasm.object_table_imports.values()) |name, *import| {
            if (!import.flags.alive or import.resolution.unpack() != .object_table) continue;
            if (!import.flags.isExported(wasm.exportsAll())) continue;
            try appendString(gpa, binary_bytes, name.slice(wasm));
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.table));
            const index: Wasm.TableIndex = .fromResolution(wasm, import.resolution);
            try appendLeb128(gpa, binary_bytes, @backingInt(index));
            exports_len += 1;
        };

        if (export_memory) {
            const name = "memory";
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.memory));
            try appendLeb128(gpa, binary_bytes, @as(u32, 0));
            exports_len += 1;
        }

        for (wasm.global_exports.items) |exp| {
            const name = exp.name.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.global));
            const imports_len: u32 = @intCast(f.global_imports.entries.len);
            try appendLeb128(gpa, binary_bytes, imports_len + @backingInt(exp.global_index));
        }
        exports_len += wasm.global_exports.items.len;

        for (f.exported_data.items, f.global_imports.entries.len + wasm.globals.entries.len..) |data, global_index| {
            try appendString(gpa, binary_bytes, data.name.slice(wasm));
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.global));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
        }
        exports_len += f.exported_data.items.len;

        if (!is_obj) for (wasm.tags.keys(), wasm.tag_imports.entries.len..) |tag, tag_index| {
            if (!tag.ptr(wasm).flags.isExported(wasm.exportsAll())) continue;
            try appendString(gpa, binary_bytes, tag.ptr(wasm).name.slice(wasm) orelse continue);
            try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.tag));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
            exports_len += 1;
        };

        if (exports_len > 0) {
            replaceVecSectionHeader(binary_bytes, header_offset, .@"export", @intCast(exports_len));
            section_index += 1;
        } else {
            binary_bytes.shrinkRetainingCapacity(header_offset);
        }
    }

    // start section
    if (wasm.functions.getIndex(.__wasm_init_memory) orelse
        wasm.functions.getIndex(.__wasm_apply_global_relocs)) |func_index|
    {
        try emitStartSection(gpa, binary_bytes, .fromFunctionIndex(wasm, @fromBackingInt(@intCast(func_index))));
        section_index += 1;
    }

    // element section
    if (!is_obj and f.indirect_function_table.entries.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);

        // indirect function table elements
        const table_index: u32 = @intCast(
            wasm.table_imports.getIndex(wasm.preloaded_strings.__indirect_function_table) orelse
                (wasm.table_imports.entries.len + wasm.tables.getIndex(.__indirect_function_table).?),
        );
        // passive with implicit 0-index table or set table index manually
        const flags: u32 = if (table_index == 0) 0x0 else 0x02;
        try appendLeb128(gpa, binary_bytes, flags);
        if (flags == 0x02) {
            try appendLeb128(gpa, binary_bytes, table_index);
        }
        // We start at index 1, so unresolved function pointers are invalid
        {
            var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, binary_bytes);
            defer binary_bytes.* = aw.toArrayList();
            try emitInit(&aw.writer, if (is_pic) baseInit(wasm, .__table_base) else addressInit(1, is64));
        }
        if (flags == 0x02) {
            try appendLeb128(gpa, binary_bytes, @as(u8, 0)); // represents funcref
        }
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(f.indirect_function_table.entries.len)));
        for (f.indirect_function_table.keys()) |func_index| {
            try appendLeb128(gpa, binary_bytes, @backingInt(func_index));
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .element, 1);
        section_index += 1;
    }

    // When the shared-memory option is enabled, we *must* emit the 'data count' section.
    if (f.data_segment_groups.items.len > 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        replaceVecSectionHeader(binary_bytes, header_offset, .data_count, @intCast(f.data_segment_groups.items.len));
        section_index += 1;
    }

    // Code section.
    if (wasm.functions.count() != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        const section_offset = binary_bytes.items.len - uleb128size(@intCast(wasm.functions.count()));

        try f.function_offsets.appendNTimes(gpa, no_offset, wasm.functions.entries.len);
        for (wasm.functions.keys(), f.function_offsets.items, 0..) |resolution, *code_offset, function_number| switch (resolution.unpack(wasm)) {
            .unresolved => unreachable,
            .__wasm_apply_global_tls_relocs => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitApplyGlobalTlsRelocsFunction(wasm, binary_bytes, is64);
            },
            .__wasm_apply_global_relocs => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitApplyGlobalRelocsFunction(wasm, binary_bytes, is64);
            },
            .__wasm_apply_data_relocs => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitApplyDataRelocsFunction(f, wasm, binary_bytes, is64);
            },
            .undefined_weak => try binary_bytes.appendSlice(gpa, &.{
                3, // size
                0, // no locals
                @backingInt(std.wasm.Opcode.@"unreachable"),
                @backingInt(std.wasm.Opcode.end),
            }),
            .command_export => |i| {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitCommandExport(wasm, binary_bytes, i.ptr(wasm).*);
            },
            .__wasm_call_ctors => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitCallCtorsFunction(wasm, binary_bytes);
            },
            .__wasm_init_memory => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitInitMemoryFunction(wasm, binary_bytes);
            },
            .__wasm_init_tls => {
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);
                try emitInitTlsFunction(wasm, binary_bytes);
            },
            .object_function => |i| {
                const ptr = i.ptr(wasm);
                const code = ptr.code.slice(wasm);
                try appendLeb128(gpa, binary_bytes, code.len);
                const code_start = binary_bytes.items.len;
                const output_offset: u32 = @intCast(binary_bytes.items.len - section_offset);
                code_offset.* = output_offset;
                try binary_bytes.appendSlice(gpa, code);
                if (is_obj) {
                    try processRelocs(
                        wasm,
                        &f.code_relocs,
                        output_offset,
                        ptr.offset,
                        ptr.relocations(wasm),
                    );
                } else {
                    applyRelocs(binary_bytes.items[code_start..], ptr.offset, 0, ptr.relocations(wasm), wasm);
                }
            },
            .zcu_func => |i| {
                const function_offset: u32 = @intCast(binary_bytes.items.len - section_offset);
                const code_start = try reserveSize(gpa, binary_bytes);
                defer replaceSize(binary_bytes, code_start);

                log.debug("lowering function code for '{s}'", .{resolution.name(wasm).?});

                const zcu = comp.zcu.?;
                const ip = &zcu.intern_pool;
                const ip_index = i.key(wasm).*;
                switch (ip.indexToKey(ip_index)) {
                    .enum_type => {
                        try emitTagIndexFunction(wasm, binary_bytes, ip_index);
                    },
                    else => {
                        if (!zcu_references.?.contains(.wrap(.{ .func = ip_index }))) {
                            try binary_bytes.appendSlice(gpa, &.{
                                0, // no locals
                                @backingInt(std.wasm.Opcode.@"unreachable"),
                                @backingInt(std.wasm.Opcode.end),
                            });
                            continue;
                        }
                        const func = i.value(wasm).function;
                        const mir: Mir = .{
                            .instructions = wasm.mir_instructions.slice().subslice(func.instructions_off, func.instructions_len),
                            .extra = wasm.mir_extra.items[func.extra_off..][0..func.extra_len],
                            .locals = wasm.mir_locals.items[func.locals_off..][0..func.locals_len],
                            .prologue = func.prologue,
                            // These fields are unused by `lower`.
                            .uavs = undefined,
                            .indirect_function_set = undefined,
                            .func_tys = undefined,
                            .error_name_table_ref_count = undefined,
                        };
                        const body_start: u32 = @intCast(binary_bytes.items.len);
                        const relocs_start: u32 = @intCast(wasm.zcu_relocations.len);
                        defer wasm.zcu_relocations.shrinkRetainingCapacity(relocs_start);
                        const first_line: u32 = @intCast(f.debug.lines.items.len);
                        const described = comp.config.debug_format != .strip and
                            !zcu.navFileScope(zcu.funcInfo(ip_index).owner_nav).mod.?.strip;
                        f.debug.on = described;
                        try mir.lower(wasm, binary_bytes);
                        if (described) {
                            const body_end: u32 = @intCast(binary_bytes.items.len);
                            try f.debug.finish(
                                gpa,
                                @intCast(function_number),
                                ip_index,
                                first_line,
                                function_offset + uleb128size(body_end - body_start),
                                body_start,
                                body_end,
                            );
                        }
                        const relocs_len: u32 = @intCast(wasm.zcu_relocations.len - relocs_start);
                        if (is_obj) {
                            const body_len: u32 = @intCast(binary_bytes.items.len - @as(usize, body_start));
                            const output_offset = function_offset + uleb128size(body_len);
                            try processZcuRelocs(
                                wasm,
                                &f.code_relocs,
                                output_offset,
                                body_start,
                                .{ .off = relocs_start, .len = relocs_len },
                            );
                        }
                    },
                }
            },
        };

        replaceVecSectionHeader(binary_bytes, header_offset, .code, @intCast(wasm.functions.entries.len));
        code_section_index = section_index;
        section_index += 1;
    }

    if (!is_obj) {
        for (wasm.uav_fixups.items) |uav_fixup| {
            const ds_id: Wasm.DataSegmentId = .pack(wasm, .{ .uav_exe = uav_fixup.uavs_exe_index });
            const vaddr = f.data_segments.get(ds_id).? + uav_fixup.addend;
            if (!is64) {
                mem.writeInt(u32, wasm.string_bytes.items[uav_fixup.offset..][0..4], vaddr, .little);
            } else {
                mem.writeInt(u64, wasm.string_bytes.items[uav_fixup.offset..][0..8], vaddr, .little);
            }
        }
        for (wasm.nav_fixups.items) |nav_fixup| {
            const vaddr = wasm.navAddr(nav_fixup.nav_index) + nav_fixup.addend;
            if (!is64) {
                mem.writeInt(u32, wasm.string_bytes.items[nav_fixup.offset..][0..4], vaddr, .little);
            } else {
                mem.writeInt(u64, wasm.string_bytes.items[nav_fixup.offset..][0..8], vaddr, .little);
            }
        }
        // `__wasm_apply_data_relocs` writes these: there may be none here with the address of a function.
        if (!is_pic) for (wasm.func_table_fixups.items) |fixup| {
            const table_index: IndirectFunctionTableIndex = .fromIpNav(wasm, fixup.nav_index);
            if (!is64) {
                mem.writeInt(u32, wasm.string_bytes.items[fixup.offset..][0..4], table_index.toAbi(), .little);
            } else {
                mem.writeInt(u64, wasm.string_bytes.items[fixup.offset..][0..8], table_index.toAbi(), .little);
            }
        };
    }

    // Data section.
    if (f.data_segment_groups.items.len != 0) {
        const header_offset = try reserveVecSectionHeader(gpa, binary_bytes);
        const section_offset = binary_bytes.items.len - uleb128size(@intCast(f.data_segment_groups.items.len));

        var group_index: u32 = 0;
        var segment_offset: u32 = 0;
        var group_start_addr: u32 = data_vaddr;
        var group_end_addr = f.data_segment_groups.items[group_index].end_addr;
        var first_segment_in_group = true;
        for (segment_ids, segment_vaddrs) |segment_id, segment_vaddr| {
            if (segment_vaddr >= group_end_addr) {
                try binary_bytes.appendNTimes(gpa, 0, group_end_addr - group_start_addr - segment_offset);
                group_index += 1;
                if (group_index >= f.data_segment_groups.items.len) {
                    // All remaining segments are zero.
                    break;
                }
                group_start_addr = group_end_addr;
                group_end_addr = f.data_segment_groups.items[group_index].end_addr;
                segment_offset = 0;
                first_segment_in_group = true;
            }
            if (first_segment_in_group) {
                first_segment_in_group = false;
                // The bytes between two groups belong to neither, so that the addresses in
                // `__wasm_init_memory` and `__wasm_init_tls` are those of the data.
                if (!is_obj) group_start_addr = segment_vaddr;
                const group_size = group_end_addr - group_start_addr;
                log.debug("emit data section group, {d} bytes", .{group_size});
                const flags: Object.DataSegmentFlags = if (segment_id.isPassive(wasm)) .passive else .active;
                try appendLeb128(gpa, binary_bytes, @backingInt(flags));
                // Passive segments are initialized at runtime.
                if (flags != .passive) {
                    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, binary_bytes);
                    defer binary_bytes.* = aw.toArrayList();
                    if (is_pic) assert(group_start_addr == 0);
                    try emitInit(&aw.writer, if (is_pic) baseInit(wasm, .__memory_base) else addressInit(group_start_addr, is64));
                }
                try appendLeb128(gpa, binary_bytes, group_size);
            }
            if (segment_id.isEmpty(wasm)) {
                if (is_obj) {
                    const group_size = group_end_addr - group_start_addr;
                    try binary_bytes.appendNTimes(gpa, 0, group_size - segment_offset);
                    segment_offset = group_size;
                }
                continue;
            }

            // Padding for alignment.
            const needed_offset = segment_vaddr - group_start_addr;
            try binary_bytes.appendNTimes(gpa, 0, needed_offset - segment_offset);
            segment_offset = needed_offset;

            const code_start = binary_bytes.items.len;
            const output_offset: u32 = @intCast(binary_bytes.items.len - section_offset);
            append: {
                const code = switch (segment_id.unpack(wasm)) {
                    .__zig_error_names => {
                        try binary_bytes.appendSlice(gpa, wasm.error_name_bytes.items);
                        break :append;
                    },
                    .__zig_error_name_table => {
                        if (is_obj) {
                            try emitRelocatableNameTable(
                                wasm,
                                binary_bytes,
                                &f.data_relocs,
                                output_offset,
                                wasm.error_name_offs.items,
                                wasm.error_name_bytes.items,
                                .__zig_error_names,
                            );
                        } else {
                            const base = f.data_segments.get(.__zig_error_names).?;
                            try emitTagNameTable(wasm, binary_bytes, wasm.error_name_offs.items, wasm.error_name_bytes.items, base, is64);
                        }
                        break :append;
                    },
                    .__zig_tag_names => {
                        try binary_bytes.appendSlice(gpa, wasm.tag_name_bytes.items);
                        break :append;
                    },
                    .__zig_tag_name_table => {
                        if (is_obj) {
                            try emitRelocatableNameTable(
                                wasm,
                                binary_bytes,
                                &f.data_relocs,
                                output_offset,
                                wasm.tag_name_offs.items,
                                wasm.tag_name_bytes.items,
                                .__zig_tag_names,
                            );
                        } else {
                            const base = f.data_segments.get(.__zig_tag_names).?;
                            try emitTagNameTable(wasm, binary_bytes, wasm.tag_name_offs.items, wasm.tag_name_bytes.items, base, is64);
                        }
                        break :append;
                    },
                    .object => |i| {
                        const ptr = i.ptr(wasm);
                        try binary_bytes.appendSlice(gpa, ptr.payload.slice(wasm));
                        if (is_obj) {
                            try processRelocs(
                                wasm,
                                &f.data_relocs,
                                output_offset,
                                ptr.offset,
                                ptr.relocations(wasm),
                            );
                        } else {
                            applyRelocs(binary_bytes.items[code_start..], ptr.offset, segment_vaddr, ptr.relocations(wasm), wasm);
                        }
                        break :append;
                    },
                    inline .uav_obj, .nav_obj => |i| {
                        const zcu_data = i.value(wasm);
                        try binary_bytes.appendSlice(gpa, zcu_data.code.slice(wasm));
                        try processZcuRelocs(
                            wasm,
                            &f.data_relocs,
                            output_offset,
                            zcu_data.code.off.unwrap().?,
                            zcu_data.relocs,
                        );
                        break :append;
                    },
                    inline .uav_exe, .nav_exe => |i| i.value(wasm).code,
                };
                try binary_bytes.appendSlice(gpa, code.slice(wasm));
            }
            segment_offset += @intCast(binary_bytes.items.len - code_start);
        }
        // Thread-local data can end in zeroes.
        if (!is_obj and group_index < f.data_segment_groups.items.len) {
            try binary_bytes.appendNTimes(gpa, 0, group_end_addr - group_start_addr - segment_offset);
        }

        replaceVecSectionHeader(binary_bytes, header_offset, .data, @intCast(f.data_segment_groups.items.len));
        data_section_index = section_index;
        section_index += 1;
    }

    const main_sections_len = binary_bytes.items.len;
    try emitCustomSections(f, wasm, binary_bytes, &section_index);

    if (is_obj) {
        var symbol_table_offsets: SymbolTableOffsets = undefined;
        {
            const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
            defer writeCustomSectionHeader(binary_bytes, header_offset);

            const linking_name = "linking";
            try appendLeb128(gpa, binary_bytes, @as(u32, linking_name.len));
            try binary_bytes.appendSlice(gpa, linking_name);

            try appendLeb128(gpa, binary_bytes, @as(u32, 2));

            // WASM_SEGMENT_INFO
            {
                const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.segment_info));

                const total_data_segments: u32 = @intCast(f.data_segment_groups.items.len);
                try appendLeb128(gpa, binary_bytes, total_data_segments);

                for (f.data_segment_groups.items) |group| {
                    const segment = group.first_segment;
                    const name, _ = splitSegmentName(segment.name(wasm));
                    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                    try binary_bytes.appendSlice(gpa, name);

                    try appendLeb128(gpa, binary_bytes, @as(u32, segment.alignment(wasm).toLog2Units()));

                    var flags: u32 = 0;
                    if (segment.isStrings(wasm)) flags |= 1;
                    if (segment.isTls(wasm)) flags |= 2;
                    if (segment.isRetain(wasm)) flags |= 4;
                    try appendLeb128(gpa, binary_bytes, flags);
                }
            }

            // WASM_SYMBOL_TABLE
            {
                const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.symbol_table));

                const total_symbols: u32 = @intCast(
                    f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
                        wasm.functions.entries.len +
                        f.function_export_symbols.entries.len +
                        f.data_imports.entries.len + wasm.datas.entries.len + f.data_exports.entries.len +
                        f.global_imports.entries.len + wasm.globals.entries.len +
                        wasm.tag_imports.entries.len + wasm.tags.entries.len +
                        f.custom_sections.entries.len +
                        wasm.table_imports.entries.len + wasm.tables.entries.len,
                );
                try appendLeb128(gpa, binary_bytes, total_symbols);
                var symbol_count: u32 = 0;

                // SYMTAB_FUNCTION
                {
                    symbol_table_offsets.function = symbol_count;
                    for (f.function_imports.keys(), f.function_imports.values(), 0..) |symbol_name, i, function_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        const flags = i.flags(wasm);
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
                        if (flags.explicit_name) {
                            const name = symbol_name.slice(wasm);
                            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                            try binary_bytes.appendSlice(gpa, name);
                        }
                        symbol_count += 1;
                    }
                    const intrinsic_flags: Wasm.SymbolFlags = .{ .undefined = true };
                    for (f.intrinsic_function_imports.keys(), f.function_imports.entries.len..) |_, function_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        try appendLeb128(gpa, binary_bytes, intrinsic_flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
                        symbol_count += 1;
                    }
                    for (
                        wasm.functions.keys(),
                        f.function_imports.entries.len + f.intrinsic_function_imports.entries.len..,
                    ) |resolution, function_index| {
                        const name = resolution.name(wasm).?;
                        const flags = resolution.flags(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                    for (
                        f.function_export_symbols.keys(),
                        f.function_export_symbols.values(),
                    ) |name_string, symbol| {
                        const name = name_string.slice(wasm);
                        const function_index: Wasm.OutputFunctionIndex = .fromFunctionIndex(
                            wasm,
                            symbol.function_index,
                        );
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.function));
                        try appendLeb128(gpa, binary_bytes, symbol.flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @backingInt(function_index));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }

                // SYMTAB_DATA
                {
                    symbol_table_offsets.data = symbol_count;
                    for (f.data_imports.keys(), f.data_imports.values()) |name_string, data_index| {
                        const name = name_string.slice(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.data));
                        const flags = data_index.flags(wasm);
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                    for (wasm.datas.keys()) |resolution| {
                        var buf: [32]u8 = undefined;
                        const name = resolution.name(wasm, &buf);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.data));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());

                        const data_loc = resolution.dataLoc(wasm);
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);

                        const segment_index = f.data_segments.getIndex(data_loc.segment).?;
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(segment_index)));
                        try appendLeb128(gpa, binary_bytes, data_loc.offset);
                        try appendLeb128(gpa, binary_bytes, resolution.size(wasm));
                        symbol_count += 1;
                    }
                    for (f.data_exports.keys(), f.data_exports.values()) |name_string, symbol| {
                        const name = name_string.slice(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.data));
                        try appendLeb128(gpa, binary_bytes, symbol.flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);

                        const data_loc = symbol.resolution.dataLoc(wasm);
                        const segment_index = f.data_segments.getIndex(data_loc.segment).?;
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(segment_index)));
                        try appendLeb128(gpa, binary_bytes, data_loc.offset);
                        try appendLeb128(gpa, binary_bytes, symbol.resolution.size(wasm));
                        symbol_count += 1;
                    }
                }

                // SYMTAB_GLOBAL
                {
                    symbol_table_offsets.global = symbol_count;
                    for (f.global_imports.values(), 0..) |i, global_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.global));
                        const flags = i.flags(wasm);
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
                        if (flags.explicit_name) {
                            unreachable; // never set
                        }
                        symbol_count += 1;
                    }
                    for (wasm.globals.keys(), f.global_imports.entries.len..) |resolution, global_index| {
                        var buf: [32]u8 = undefined;
                        const name = resolution.name(wasm, &buf).?;
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.global));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }

                // SYMTAB_EVENT
                {
                    symbol_table_offsets.event = symbol_count;
                    for (wasm.tag_imports.keys(), 0..) |name, tag_index| {
                        const import = wasm.object_tag_imports.getPtr(name).?;
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.event));
                        assert(import.flags.undefined);
                        try appendLeb128(gpa, binary_bytes, import.flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
                        if (import.flags.explicit_name) try appendString(gpa, binary_bytes, name.slice(wasm));
                        symbol_count += 1;
                    }
                    for (wasm.tags.keys(), wasm.tag_imports.entries.len..) |tag, tag_index| {
                        const ptr = tag.ptr(wasm);
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.event));
                        assert(!ptr.flags.undefined);
                        try appendLeb128(gpa, binary_bytes, ptr.flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(tag_index)));
                        try appendString(gpa, binary_bytes, ptr.name.slice(wasm) orelse "");
                        symbol_count += 1;
                    }
                }

                // SYMTAB_SECTION
                {
                    symbol_table_offsets.section = symbol_count;
                    const flags: Wasm.SymbolFlags = .{ .binding = .local };
                    for (f.custom_sections.values()) |section| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.section));
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, section.section_index);
                        symbol_count += 1;
                    }
                }

                // SYMTAB_TABLE
                {
                    symbol_table_offsets.table = symbol_count;
                    for (wasm.table_imports.values(), 0..) |i, table_index| {
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.table));
                        const flags = i.value(wasm).flags;
                        assert(flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(table_index)));
                        if (flags.explicit_name) {
                            unreachable; // never set
                        }
                        symbol_count += 1;
                    }
                    for (wasm.tables.keys(), wasm.table_imports.entries.len..) |resolution, table_index| {
                        const name = resolution.name(wasm).?;
                        try binary_bytes.append(gpa, @backingInt(Object.Symbol.Tag.table));
                        const flags = resolution.flags(wasm);
                        assert(!flags.undefined);
                        try appendLeb128(gpa, binary_bytes, flags.toAbiInteger());
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(table_index)));
                        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
                        try binary_bytes.appendSlice(gpa, name);
                        symbol_count += 1;
                    }
                }
                assert(symbol_count == total_symbols);
            }

            // WASM_INIT_FUNCS
            {
                const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
                defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.init_funcs));

                try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(f.sorted_init_funcs.items.len)));

                for (f.sorted_init_funcs.items) |init_func| {
                    try appendLeb128(gpa, binary_bytes, init_func.priority);
                    const out_index: Wasm.OutputFunctionIndex = .fromObjectFunction(wasm, init_func.function_index);
                    const symbol_index: u32 = symbol_table_offsets.function + @backingInt(out_index);
                    try appendLeb128(gpa, binary_bytes, symbol_index);
                }
            }

            try emitComdatInfo(f, wasm, binary_bytes);
        }

        if (f.code_relocs.items.len != 0) try emitRelocSection(
            wasm,
            binary_bytes,
            code_section_index.?,
            "reloc.CODE",
            f.code_relocs.items,
            symbol_table_offsets,
        );
        if (f.data_relocs.items.len != 0) try emitRelocSection(
            wasm,
            binary_bytes,
            data_section_index.?,
            "reloc.DATA",
            f.data_relocs.items,
            symbol_table_offsets,
        );
        for (f.custom_sections.keys(), f.custom_sections.values()) |name, section| {
            if (section.relocs_len == 0) continue;
            const reloc_name = try gpa.print("reloc.{s}", .{name.slice(wasm)});
            defer gpa.free(reloc_name);
            try emitRelocSection(
                wasm,
                binary_bytes,
                section.section_index,
                reloc_name,
                f.custom_relocs.items[section.relocs_off..][0..section.relocs_len],
                symbol_table_offsets,
            );
        }
    } else if (comp.config.debug_format != .strip) {
        try emitNameSection(wasm, f.data_segment_groups.items, binary_bytes);
    }

    if (comp.config.debug_format != .strip) {
        // The build id is about what runs, so that an output has the same one with and without debug
        // information.
        const main_sections = binary_bytes.items[0..main_sections_len];
        switch (wasm.base.build_id) {
            .none => {},
            .fast => {
                var id: [16]u8 = undefined;
                std.crypto.hash.sha3.TurboShake128(null).hash(main_sections, &id, .{});
                try emitBuildIdSection(gpa, binary_bytes, &id);
            },
            .md5 => {
                var id: [std.crypto.hash.Md5.digest_length]u8 = undefined;
                std.crypto.hash.Md5.hash(main_sections, &id, .{});
                try emitBuildIdSection(gpa, binary_bytes, &id);
            },
            .sha1 => {
                var id: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
                std.crypto.hash.Sha1.hash(main_sections, &id, .{});
                try emitBuildIdSection(gpa, binary_bytes, &id);
            },
            .uuid => {
                var id: [16]u8 = undefined;
                io.random(&id);
                id[6] = (id[6] & 0x0f) | 0x40; // version 4
                id[8] = (id[8] & 0x3f) | 0x80; // variant 1
                try emitBuildIdSection(gpa, binary_bytes, &id);
            },
            .hexstring => |hs| try emitBuildIdSection(gpa, binary_bytes, hs.toSlice()),
        }

        try emitProducerSection(wasm, binary_bytes);
    }
    // Whoever links or runs the output has to know them, whether or not there is debug information.
    if (is_obj or comp.config.debug_format != .strip) try emitFeaturesSection(gpa, binary_bytes, target);

    // Finally, write the entire binary into the file.
    var file_writer = wasm.base.file.?.writer(io, &.{});
    if (wasm.base.isStaticLib()) {
        const builder = &wasm.archive_builder;
        // restore for incremental
        const file_names_len = builder.file_names.items.len;
        defer builder.file_names.shrinkRetainingCapacity(file_names_len);
        const members_len = builder.members.items.len;
        defer builder.members.shrinkRetainingCapacity(members_len);
        const symbol_names_len = builder.symbol_names.items.len;
        defer builder.symbol_names.shrinkRetainingCapacity(symbol_names_len);
        const symbol_offsets_len = builder.symbol_offsets.items.len;
        defer builder.symbol_offsets.shrinkRetainingCapacity(symbol_offsets_len);

        // TODO: pass ZCU data and symbols to write, so reparsing not needed
        if (comp.zcu != null) {
            const name = try gpa.print("{s}_zcu.o", .{comp.root_name});
            defer gpa.free(name);
            try builder.append(gpa, name, binary_bytes.items);
        }
        builder.write(&file_writer.interface) catch |err| switch (err) {
            error.WriteFailed => return file_writer.err.?,
        };
    } else {
        file_writer.interface.writeAll(binary_bytes.items) catch |err| switch (err) {
            error.WriteFailed => return file_writer.err.?,
        };
    }
    file_writer.end() catch |err| switch (err) {
        error.WriteFailed => return file_writer.err.?,
        else => |e| return e,
    };
}

/// Weak references may stay without a definition.
fn resolveUndefinedWeak(f: *Flush, wasm: *Wasm) !void {
    const gpa = wasm.base.comp.gpa;
    var i: usize = 0;
    while (i < f.function_imports.entries.len) {
        switch (f.function_imports.values()[i].unpack(wasm)) {
            .zcu_import => {},
            .object_function_import => |index| if (index.value(wasm).flags.binding == .weak) {
                const resolution: Wasm.FunctionImport.Resolution = .pack(wasm, .{ .undefined_weak = index });
                try wasm.functions.put(gpa, resolution, {});
                index.value(wasm).resolution = resolution;
                f.function_imports.swapRemoveAt(i);
                continue;
            },
        }
        i += 1;
    }
    i = 0;
    while (i < f.data_imports.entries.len) {
        const is_defined = switch (f.data_imports.values()[i].unpack(wasm)) {
            // `Wasm.navAddr` knows both.
            .zcu_import => |index| wasm.syntheticData(f.data_imports.keys()[i]) != null or
                index.flags(wasm).binding == .weak,
            .object_data_import => |index| weak: {
                if (index.value(wasm).flags.binding != .weak) break :weak false;
                index.value(wasm).resolution = .__undefined_weak;
                break :weak true;
            },
        };
        if (is_defined) {
            f.data_imports.swapRemoveAt(i);
        } else {
            i += 1;
        }
    }
}

const VirtualAddrs = struct {
    global_base: u32,
    /// The lowest address of the stack.
    stack_low: u32,
    stack_pointer: u32,
    /// The end of all data, the zero-initialized one included.
    data_end: u32,
    heap_base: u32,
    heap_end: u32,
    wasm_first_page_end: u32,
    /// Initial value of `__tls_base`. With shared memory every thread sets its own.
    tls_base: ?u32,
    /// Address of the thread-local data, which thread-local relocations are relative to.
    tls_start: ?u32,
    tls_align: Alignment,
    tls_size: ?u32,
    init_memory_flag: ?u32,
    /// The zero-initialized data at the end of the data, which has no segment in the output.
    bss: ?struct { start: u32, end: u32 },
};

/// WASM_COMDAT_INFO. What became of the members of a group was decided by the resolution of their
/// symbols; the group consists of those that are in the output.
fn emitComdatInfo(f: *Flush, wasm: *Wasm, binary_bytes: *ArrayList(u8)) !void {
    const gpa = wasm.base.comp.gpa;
    const kinds = wasm.object_comdat_symbols.items(.kind);
    const indexes = wasm.object_comdat_symbols.items(.index);

    var groups: std.array_hash_map.Auto(String, std.array_hash_map.Auto([2]u32, void)) = .empty;
    defer {
        for (groups.values()) |*members| members.deinit(gpa);
        groups.deinit(gpa);
    }
    for (wasm.objects.items) |*object| {
        if (!object.is_included) continue;
        for (wasm.object_comdats.items[object.comdats.off..][0..object.comdats.len]) |*comdat| {
            const range = comdat.symbols;
            for (kinds[range.off..][0..range.len], indexes[range.off..][0..range.len]) |kind, index| {
                const output_index: u32 = switch (kind) {
                    // In relocatable output each segment is a group of its own.
                    .data => @intCast(f.data_segments.getIndex(.pack(wasm, .{
                        .object = @fromBackingInt(@intCast(index)),
                    })) orelse continue),
                    .function => @backingInt(Wasm.OutputFunctionIndex.fromResolution(
                        wasm,
                        .fromObjectFunction(wasm, @fromBackingInt(@intCast(index))),
                    ) orelse continue),
                    .global => @backingInt(Wasm.GlobalIndex.fromResolution(
                        wasm,
                        .fromObjectGlobal(wasm, @fromBackingInt(@intCast(index))),
                    ) orelse continue),
                    .event => @backingInt(Wasm.OutputTagIndex.fromObjectTag(
                        wasm,
                        @fromBackingInt(@intCast(index)),
                    ) orelse continue),
                    // Sections of the same name become one, which belongs to no group.
                    .section, .table => continue,
                };
                const gop = try groups.getOrPut(gpa, comdat.name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.put(gpa, .{ @backingInt(kind), output_index }, {});
            }
        }
    }
    if (groups.entries.len == 0) return;

    const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer replaceHeader(binary_bytes, sub_offset, @backingInt(Object.SubsectionType.comdat_info));
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(groups.entries.len)));
    for (groups.keys(), groups.values()) |name, *members| {
        try appendString(gpa, binary_bytes, name.slice(wasm));
        try appendLeb128(gpa, binary_bytes, @as(u32, 0)); // flags
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(members.entries.len)));
        for (members.keys()) |member| {
            for (member) |int| try appendLeb128(gpa, binary_bytes, int);
        }
    }
}

/// Joins the custom sections of the objects by name. Among them is the debug information of C code,
/// which refers to offsets in the code section and in other custom sections.
fn emitCustomSections(f: *Flush, wasm: *Wasm, binary_bytes: *ArrayList(u8), section_index: *u32) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const strip = comp.config.debug_format == .strip;
    const section_indexes = wasm.object_custom_segments.keys();
    const segments = wasm.object_custom_segments.values();

    // Of several groups of the same name the sections of one are used (`-fdebug-types-section`).
    var comdat_names: std.array_hash_map.Auto(String, void) = .empty;
    defer comdat_names.deinit(gpa);
    var discarded: std.array_hash_map.Auto(Wasm.ObjectSectionIndex, void) = .empty;
    defer discarded.deinit(gpa);

    for (wasm.objects.items) |*object| {
        if (!object.is_included) continue;
        for (wasm.object_comdats.items[object.comdats.off..][0..object.comdats.len]) |*comdat| {
            const gop = try comdat_names.getOrPut(gpa, comdat.name);
            if (!gop.found_existing) continue;
            for (comdat.symbols.off..comdat.symbols.off + comdat.symbols.len) |symbol_index| {
                const symbol = wasm.object_comdat_symbols.get(symbol_index);
                if (symbol.kind == .section) try discarded.put(gpa, @fromBackingInt(@intCast(symbol.index)), {});
            }
        }
        const range = object.custom_segments;
        for (section_indexes[range.off..][0..range.len], segments[range.off..][0..range.len]) |i, *segment| {
            if (strip and segment.isDebug(wasm)) continue;
            if (discarded.contains(i)) continue;
            const gop = try f.custom_sections.getOrPut(gpa, segment.section_name);
            if (!gop.found_existing) gop.value_ptr.* = .{
                .size = 0,
                .section_index = undefined,
                .relocs_off = 0,
                .relocs_len = 0,
            };
            try f.custom_section_offsets.put(gpa, i, gop.value_ptr.size);
            gop.value_ptr.size += segment.payload.len;
        }
    }

    // The program's own ones come last.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own: ?Debug.Sections = if (f.debug.functions.items.len == 0) null else own: {
        var program: Debug.Program = .{ .zcu = comp.zcu.?, .arena = arena };
        break :own try f.debug.write(arena, &program, .{
            .producer = "sig " ++ build_options.version,
            .name = comp.root_name,
            .dir = comp.dirs.cwd,
            .address_size = switch (comp.root_mod.resolved_target.result.cpu.arch) {
                .wasm64 => 8,
                else => 4,
            },
        });
    };
    var own_names: [Debug.Kind.n]String = undefined;
    var own_offsets: [Debug.Kind.n]u32 = undefined;
    if (own) |*x| for (&own_names, &own_offsets, x.bytes, 0..) |*name, *offset, bytes, k| {
        name.* = try wasm.internString(Debug.Kind.name(@fromBackingInt(@intCast(k))));
        const gop = try f.custom_sections.getOrPut(gpa, name.*);
        if (!gop.found_existing) gop.value_ptr.* = .{
            .size = 0,
            .section_index = undefined,
            .relocs_off = 0,
            .relocs_len = 0,
        };
        offset.* = gop.value_ptr.size;
        gop.value_ptr.size += @intCast(bytes.len);
    };

    for (f.custom_sections.keys(), f.custom_sections.values()) |name, *section| {
        section.section_index = section_index.*;
        section_index.* += 1;
        section.relocs_off = @intCast(f.custom_relocs.items.len);

        const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer writeCustomSectionHeader(binary_bytes, header_offset);
        const name_slice = name.slice(wasm);
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name_slice.len)));
        try binary_bytes.appendSlice(gpa, name_slice);

        for (section_indexes, segments) |i, *segment| {
            if (segment.section_name != name) continue;
            const offset = f.custom_section_offsets.get(i) orelse continue;
            const start = binary_bytes.items.len;
            try binary_bytes.appendSlice(gpa, segment.payload.slice(wasm));
            const relocs = wasm.object_relocations_table.get(i) orelse continue;
            try relocateCustomSection(f, wasm, name_slice, binary_bytes.items[start..], offset, relocs);
        }
        if (own) |*x| if (mem.findScalar(String, &own_names, name)) |k| {
            const start = binary_bytes.items.len;
            try binary_bytes.appendSlice(gpa, x.bytes[k]);
            try relocateOwn(f, wasm, x, @fromBackingInt(@intCast(k)), binary_bytes.items[start..], &own_names, &own_offsets);
        };
        section.relocs_len = @intCast(f.custom_relocs.items.len - section.relocs_off);
    }
}

/// The same for the part `code` of a section that describes the program's own functions.
fn relocateOwn(
    f: *Flush,
    wasm: *Wasm,
    sections: *const Debug.Sections,
    kind: Debug.Kind,
    code: []u8,
    names: *const [Debug.Kind.n]String,
    offsets: *const [Debug.Kind.n]u32,
) Allocator.Error!void {
    const comp = wasm.base.comp;
    const is_obj = wasm.base.isRelocatable();
    const is64 = comp.root_mod.resolved_target.result.cpu.arch == .wasm64;
    for (sections.relocs) |r| {
        if (r.in != kind) continue;
        const reloc: Relocation = switch (r.to) {
            .code => |to| reloc: {
                const function = &f.debug.functions.items[to.function];
                // For objects the linker that joins them adds everything.
                const value: u32 = if (is_obj) 0 else function.offset + to.add;
                if (is64) mem.writeInt(u64, code[r.offset..][0..8], value, .little) else mem.writeInt(u32, code[r.offset..][0..4], value, .little);
                break :reloc .{
                    .tag = if (is64) .function_offset_i64 else .function_offset_i32,
                    .offset = undefined,
                    .pointee = .{ .function = .fromOutputFunctionIndex(.fromFunctionIndex(wasm, @fromBackingInt(function.index))) },
                    .addend = @intCast(to.add),
                };
            },
            .section => |to| reloc: {
                const value = offsets[@backingInt(to)];
                mem.writeInt(u32, code[r.offset..][0..4], value, .little);
                break :reloc .{
                    .tag = .section_offset_i32,
                    .offset = undefined,
                    .pointee = .{ .section = @intCast(f.custom_sections.getIndex(names[@backingInt(to)]).?) },
                    .addend = @intCast(value),
                };
            },
        };
        if (!is_obj) continue;
        var own = reloc;
        own.offset = offsets[@backingInt(kind)] + r.offset;
        try f.custom_relocs.append(comp.gpa, own);
    }
}

/// `code` is the part of the custom section that comes from one object, and `code_offset` where it
/// begins. Nothing is kept in the output because debug information describes it. What is not in the
/// output has a value which no code and no data has.
fn relocateCustomSection(
    f: *Flush,
    wasm: *Wasm,
    section_name: []const u8,
    code: []u8,
    code_offset: u32,
    relocs: Wasm.ObjectRelocation.Slice,
) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const is_obj = wasm.base.isRelocatable();
    // All ones begin a new base address in the older kind of lists.
    const dead: u64 = if (mem.eql(u8, section_name, ".debug_ranges") or mem.eql(u8, section_name, ".debug_loc"))
        std.math.maxInt(u64) - 1
    else
        std.math.maxInt(u64);

    for (relocs.tags(wasm), relocs.pointees(wasm), relocs.offsets(wasm), relocs.addends(wasm)) |tag, pointee, offset, addend| {
        // For executables the value, for objects what the symbol is.
        const Target = struct { value: u64 = 0, pointee: Relocation.Pointee = undefined };
        const target: ?Target, const out_tag: Object.RelocationType = switch (tag) {
            .function_offset_i32,
            .function_offset_i64,
            .function_import_offset_i32,
            .function_import_offset_i64,
            => .{ t: {
                const i = switch (tag) {
                    .function_offset_i32, .function_offset_i64 => Wasm.FunctionIndex.fromResolution(
                        wasm,
                        .fromObjectFunction(wasm, pointee.function),
                    ),
                    else => Wasm.FunctionIndex.fromSymbolName(wasm, pointee.symbol_name),
                } orelse break :t null;
                const function_offset = f.function_offsets.items[@backingInt(i)];
                if (function_offset == no_offset) break :t null;
                if (is_obj) break :t .{ .pointee = .{ .function = .fromOutputFunctionIndex(.fromFunctionIndex(wasm, i)) } };
                break :t .{ .value = addSigned(function_offset, addend) };
            }, switch (tag) {
                .function_offset_i64, .function_import_offset_i64 => .function_offset_i64,
                else => .function_offset_i32,
            } },

            .memory_addr_i32,
            .memory_addr_i64,
            .memory_addr_import_i32,
            .memory_addr_import_i64,
            => .{ t: {
                const resolution: Wasm.ObjectDataImport.Resolution = switch (tag) {
                    .memory_addr_i32, .memory_addr_i64 => .fromObjectDataIndex(wasm, pointee.data),
                    else => r: {
                        if (wasm.object_data_imports.getPtr(pointee.symbol_name)) |import| {
                            if (import.resolution != .unresolved) break :r import.resolution;
                        }
                        break :t null;
                    },
                };
                if (is_obj) break :t .{ .pointee = .{
                    .data = .fromOutputDataIndex(Wasm.OutputDataIndex.fromResolution(wasm, resolution) orelse break :t null),
                } };
                if (wasm.syntheticDataAddr(resolution)) |addr| break :t .{ .value = addSigned(addr, addend) };
                const data_loc = resolution.dataLoc(wasm);
                const segment_addr = f.data_segments.get(data_loc.segment) orelse break :t null;
                break :t .{ .value = addSigned(segment_addr + data_loc.offset, addend) };
            }, switch (tag) {
                .memory_addr_i64, .memory_addr_import_i64 => .memory_addr_i64,
                else => .memory_addr_i32,
            } },

            .global_index_i32, .global_import_index_i32 => .{ t: {
                const i: Wasm.GlobalIndex = i: {
                    const resolution: Wasm.GlobalImport.Resolution = switch (tag) {
                        .global_index_i32 => .fromObjectGlobal(wasm, pointee.global),
                        else => r: {
                            if (f.global_imports.getIndex(pointee.symbol_name)) |import_index| {
                                break :i @fromBackingInt(@intCast(import_index));
                            }
                            const import = wasm.object_global_imports.getPtr(pointee.symbol_name) orelse break :t null;
                            // Debug information can be all that names the stack pointer in an object.
                            if (import.resolution == .unresolved and
                                pointee.symbol_name == wasm.preloaded_strings.__stack_pointer) break :r .__stack_pointer;
                            break :r import.resolution;
                        },
                    };
                    break :i Wasm.GlobalIndex.fromResolution(wasm, resolution) orelse break :t null;
                };
                break :t .{ .value = @backingInt(i), .pointee = .{ .global = i } };
            }, .global_index_i32 },

            .section_offset_i32 => .{ t: {
                const section_offset = f.custom_section_offsets.get(pointee.section) orelse break :t null;
                const name = wasm.object_custom_segments.getPtr(pointee.section).?.section_name;
                break :t .{
                    .value = addSigned(section_offset, addend),
                    .pointee = .{ .section = @intCast(f.custom_sections.getIndex(name).?) },
                };
            }, .section_offset_i32 },

            else => return comp.link_diags.fail("unsupported relocation {t} in section '{s}'", .{ tag, section_name }),
        };

        const value = if (target) |t| t.value else dead;
        switch (out_tag) {
            .function_offset_i64, .memory_addr_i64 => {
                if (offset > code.len or code.len - offset < 8) return badOffset(comp, section_name, offset);
                mem.writeInt(u64, code[offset..][0..8], value, .little);
            },
            else => {
                if (offset > code.len or code.len - offset < 4) return badOffset(comp, section_name, offset);
                mem.writeInt(u32, code[offset..][0..4], @truncate(value), .little);
            },
        }

        if (is_obj) if (target) |t| try f.custom_relocs.append(gpa, .{
            .tag = out_tag,
            .offset = code_offset + offset,
            .pointee = t.pointee,
            .addend = switch (out_tag) {
                // The symbol is for the whole section of the output.
                .section_offset_i32 => @intCast(t.value),
                else => addend,
            },
        });
    }
}

fn badOffset(comp: *Compilation, section_name: []const u8, offset: u32) error{AlreadyReported} {
    return comp.link_diags.fail("relocation at {d} outside of section '{s}'", .{ offset, section_name });
}

fn addSigned(base: u32, addend: i32) u64 {
    return @as(u64, base) +% @as(u64, @bitCast(@as(i64, addend)));
}

fn emitNameSection(
    wasm: *Wasm,
    data_segment_groups: []const DataSegmentGroup,
    binary_bytes: *ArrayList(u8),
) !void {
    const f = &wasm.flush_buffer;
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    const name_name = "name";
    try appendLeb128(gpa, binary_bytes, @as(u32, name_name.len));
    try binary_bytes.appendSlice(gpa, name_name);

    if (wasm.module_name) |module_name| {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.module));
        try appendString(gpa, binary_bytes, module_name);
    }

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.function));

        const total_functions: u32 = @intCast(
            f.function_imports.entries.len + f.intrinsic_function_imports.entries.len +
                wasm.functions.entries.len,
        );
        try appendLeb128(gpa, binary_bytes, total_functions);

        for (f.function_imports.keys(), 0..) |name_index, function_index| {
            const name = name_index.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
        for (f.intrinsic_function_imports.keys(), f.function_imports.entries.len..) |name_index, function_index| {
            const name = name_index.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
        for (
            wasm.functions.keys(),
            f.function_imports.entries.len + f.intrinsic_function_imports.entries.len..,
        ) |resolution, function_index| {
            const name = resolution.name(wasm).?;
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(function_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
    }

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.global));

        const total_globals: u32 = @intCast(f.global_imports.entries.len + wasm.globals.entries.len);
        try appendLeb128(gpa, binary_bytes, total_globals);

        for (f.global_imports.keys(), 0..) |name_index, global_index| {
            const name = name_index.slice(wasm);
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
        for (wasm.globals.keys(), f.global_imports.entries.len..) |resolution, global_index| {
            var buf: [32]u8 = undefined;
            const name = resolution.name(wasm, &buf).?;
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(global_index)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
    }

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
        defer replaceHeader(binary_bytes, sub_offset, @backingInt(std.wasm.NameSubsection.data_segment));

        const total_data_segments: u32 = @intCast(data_segment_groups.len);
        try appendLeb128(gpa, binary_bytes, total_data_segments);

        for (data_segment_groups, 0..) |group, i| {
            const name, _ = splitSegmentName(group.first_segment.name(wasm));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(i)));
            try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
            try binary_bytes.appendSlice(gpa, name);
        }
    }
}

fn emitFeaturesSection(
    gpa: Allocator,
    binary_bytes: *ArrayList(u8),
    target: *const std.Target,
) Allocator.Error!void {
    const cpu_feature_count = target.cpu.features.count();
    const is64 = target.cpu.arch == .wasm64;
    // 64-bit memory is what the target is, not one of its features.
    const feature_count = cpu_feature_count + @intFromBool(is64);
    if (feature_count == 0) return;

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    const target_features = "target_features";
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(target_features.len)));
    try binary_bytes.appendSlice(gpa, target_features);

    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(feature_count)));

    if (is64) {
        try appendLeb128(gpa, binary_bytes, @as(u32, '+'));
        try appendString(gpa, binary_bytes, @tagName(Wasm.Feature.Tag.memory64));
    }

    var safety_count = cpu_feature_count;
    for (0..target.cpu.arch.allFeaturesList().len) |i| {
        const feature: std.Target.wasm.Feature = @fromBackingInt(@intCast(i));
        if (!target.cpu.has(.wasm, feature)) continue;
        safety_count -= 1;

        try appendLeb128(gpa, binary_bytes, @as(u32, '+'));
        // The hyphenated name, as wasm tooling has it.
        const name = @tagName(Wasm.Feature.Tag.fromCpuFeature(feature));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
        try binary_bytes.appendSlice(gpa, name);
    }
    assert(safety_count == 0);
}

/// https://github.com/WebAssembly/tool-conventions/blob/main/BuildId.md
fn emitBuildIdSection(gpa: Allocator, binary_bytes: *ArrayList(u8), build_id: []const u8) !void {
    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    try appendString(gpa, binary_bytes, "build_id");
    try appendString(gpa, binary_bytes, build_id);
}

/// https://github.com/WebAssembly/tool-conventions/blob/main/ProducersSection.md
fn emitProducerSection(wasm: *const Wasm, binary_bytes: *ArrayList(u8)) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    // A name stands once in a field, with the first version that was met.
    var fields: std.EnumArray(Wasm.Producer.Field, std.array_hash_map.String([]const u8)) = .initFill(.empty);
    defer for (&fields.values) |*field| field.deinit(gpa);
    if (comp.zcu != null) try fields.getPtr(.language).put(gpa, "sig", build_options.version);
    try fields.getPtr(.@"processed-by").put(gpa, "sig", build_options.version);
    for (wasm.object_producers.items) |*producer| {
        if (!producer.object_index.ptr(wasm).is_included) continue;
        const gop = try fields.getPtr(producer.field).getOrPut(gpa, producer.name.slice(wasm));
        if (!gop.found_existing) gop.value_ptr.* = producer.version.slice(wasm);
    }

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    try appendString(gpa, binary_bytes, "producers");
    var fields_len: u32 = 0;
    for (&fields.values) |*field| fields_len += @intFromBool(field.entries.len != 0);
    try appendLeb128(gpa, binary_bytes, fields_len);

    var it = fields.iterator();
    while (it.next()) |entry| {
        if (entry.value.entries.len == 0) continue;
        try appendString(gpa, binary_bytes, @tagName(entry.key));
        try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(entry.value.entries.len)));
        for (entry.value.keys(), entry.value.values()) |name, version| {
            try appendString(gpa, binary_bytes, name);
            try appendString(gpa, binary_bytes, version);
        }
    }
}

fn appendString(gpa: Allocator, binary_bytes: *ArrayList(u8), string: []const u8) Allocator.Error!void {
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(string.len)));
    try binary_bytes.appendSlice(gpa, string);
}

fn splitSegmentName(name: []const u8) struct { []const u8, []const u8 } {
    const start = @intFromBool(name.len >= 1 and name[0] == '.');
    const pivot = mem.findScalarPos(u8, name, start, '.') orelse name.len;
    return .{ name[0..pivot], name[pivot..] };
}

test FirstTable {
    const Name = enum(u32) { _ };
    const Order = FirstTable(Name);
    const keys = [_]Name{ @fromBackingInt(3), @fromBackingInt(7), @fromBackingInt(5) };
    const order: Order = .{ .keys = &keys, .first = @fromBackingInt(7) };
    try std.testing.expect(order.lessThan(1, 0));
    try std.testing.expect(!order.lessThan(0, 1));
    try std.testing.expect(!order.lessThan(1, 1));
    try std.testing.expect(order.lessThan(0, 2));
    try std.testing.expect(!order.lessThan(2, 0));
}

test splitSegmentName {
    {
        const a, const b = splitSegmentName(".data");
        try std.testing.expectEqualStrings(".data", a);
        try std.testing.expectEqualStrings("", b);
    }
}

fn wantSegmentMerge(
    wasm: *const Wasm,
    a_id: Wasm.DataSegmentId,
    b_id: Wasm.DataSegmentId,
    b_category: Wasm.DataSegmentId.Category,
) bool {
    const a_category = a_id.category(wasm);
    if (a_category != b_category) return false;
    if (a_category == .tls or b_category == .tls) return false;
    if (a_id.isPassive(wasm) != b_id.isPassive(wasm)) return false;
    if (b_category == .zero) return true;
    const a_name = a_id.name(wasm);
    const b_name = b_id.name(wasm);
    const a_prefix, _ = splitSegmentName(a_name);
    const b_prefix, _ = splitSegmentName(b_name);
    return mem.eql(u8, a_prefix, b_prefix);
}

/// section id + fixed leb contents size + fixed leb vector length
const section_header_reserve_size = 1 + 5 + 5;
const section_header_size = 5 + 1;

fn reserveVecSectionHeader(gpa: Allocator, bytes: *ArrayList(u8)) Allocator.Error!u32 {
    try bytes.appendNTimes(gpa, 0, section_header_reserve_size);
    return @intCast(bytes.items.len - section_header_reserve_size);
}

fn replaceVecSectionHeader(
    bytes: *ArrayList(u8),
    offset: u32,
    section: std.wasm.Section,
    n_items: u32,
) void {
    const size: u32 = @intCast(bytes.items.len - offset - section_header_reserve_size + uleb128size(n_items));
    var buf: [section_header_reserve_size]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte(@backingInt(section)) catch unreachable;
    w.writeUleb128(size) catch unreachable;
    w.writeUleb128(n_items) catch unreachable;
    bytes.replaceRangeAssumeCapacity(offset, section_header_reserve_size, w.buffered());
}

fn reserveCustomSectionHeader(gpa: Allocator, bytes: *ArrayList(u8)) Allocator.Error!u32 {
    try bytes.appendNTimes(gpa, 0, section_header_size);
    return @intCast(bytes.items.len - section_header_size);
}

fn writeCustomSectionHeader(bytes: *ArrayList(u8), offset: u32) void {
    return replaceHeader(bytes, offset, 0); // 0 = 'custom' section
}

fn replaceHeader(bytes: *ArrayList(u8), offset: u32, tag: u8) void {
    const size: u32 = @intCast(bytes.items.len - offset - section_header_size);
    var buf: [section_header_size]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte(tag) catch unreachable;
    w.writeUleb128(size) catch unreachable;
    bytes.replaceRangeAssumeCapacity(offset, section_header_size, w.buffered());
}

const max_size_encoding = 5;

fn reserveSize(gpa: Allocator, bytes: *ArrayList(u8)) Allocator.Error!u32 {
    try bytes.appendNTimes(gpa, 0, max_size_encoding);
    return @intCast(bytes.items.len - max_size_encoding);
}

fn replaceSize(bytes: *ArrayList(u8), offset: u32) void {
    const size: u32 = @intCast(bytes.items.len - offset - max_size_encoding);
    var buf: [max_size_encoding]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeUleb128(size) catch unreachable;
    bytes.replaceRangeAssumeCapacity(offset, max_size_encoding, w.buffered());
}

fn emitLimits(
    gpa: Allocator,
    binary_bytes: *ArrayList(u8),
    limits: std.wasm.Limits,
) Allocator.Error!void {
    try binary_bytes.append(gpa, @bitCast(limits.flags));
    try appendLeb128(gpa, binary_bytes, limits.min);
    if (limits.flags.has_max) try appendLeb128(gpa, binary_bytes, limits.max);
}

fn emitMemoryImport(
    wasm: *Wasm,
    binary_bytes: *ArrayList(u8),
    name_index: String,
    memory_import: *const Wasm.MemoryImport,
    is64: bool,
) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const module_name = memory_import.module_name.slice(wasm);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(module_name.len)));
    try binary_bytes.appendSlice(gpa, module_name);

    const name = name_index.slice(wasm);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(name.len)));
    try binary_bytes.appendSlice(gpa, name);

    try binary_bytes.append(gpa, @backingInt(std.wasm.ExternalKind.memory));
    var limits = memory_import.limits();
    limits.flags.is_64 = is64;
    try emitLimits(gpa, binary_bytes, limits);
}

fn addressInit(addr: u32, is64: bool) std.wasm.InitExpression {
    return if (is64) .{ .i64_const = addr } else .{ .i32_const = @bitCast(addr) };
}

fn emitInit(writer: *std.Io.Writer, init_expr: std.wasm.InitExpression) !void {
    switch (init_expr) {
        .i32_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.i32_const));
            try writer.writeSleb128(val);
        },
        .i64_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.i64_const));
            try writer.writeSleb128(val);
        },
        .f32_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.f32_const));
            try writer.writeInt(u32, @bitCast(val), .little);
        },
        .f64_const => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.f64_const));
            try writer.writeInt(u64, @bitCast(val), .little);
        },
        .global_get => |val| {
            try writer.writeByte(@backingInt(std.wasm.Opcode.global_get));
            try writer.writeUleb128(val);
        },
    }
    try writer.writeByte(@backingInt(std.wasm.Opcode.end));
}

pub fn emitExpr(wasm: *const Wasm, binary_bytes: *ArrayList(u8), expr: Wasm.Expr) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const slice = expr.slice(wasm);
    try binary_bytes.appendSlice(gpa, slice[0 .. slice.len + 1]); // +1 to include end opcode
}

fn uleb128size(x: u32) u32 {
    var value = x;
    var size: u32 = 0;
    while (value != 0) : (size += 1) value >>= 7;
    return size;
}

fn emitTagNameTable(
    wasm: *const Wasm,
    code: *ArrayList(u8),
    tag_name_offs: []const u32,
    tag_name_bytes: []const u8,
    base: u32,
    is64: bool,
) error{OutOfMemory}!void {
    const gpa = wasm.base.comp.gpa;
    const ptr_size_bytes: usize = if (is64) 8 else 4;
    try code.ensureUnusedCapacity(gpa, ptr_size_bytes * 2 * tag_name_offs.len);
    for (tag_name_offs) |off| {
        const name_len: u32 = @intCast(mem.findScalar(u8, tag_name_bytes[off..], 0).?);
        if (is64) {
            mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), base + off, .little);
            mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), name_len, .little);
        } else {
            mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), base + off, .little);
            mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), name_len, .little);
        }
    }
}

fn emitRelocatableNameTable(
    wasm: *const Wasm,
    code: *ArrayList(u8),
    relocs: *ArrayList(Relocation),
    output_offset: u32,
    name_offs: []const u32,
    name_bytes: []const u8,
    names_resolution: Wasm.ObjectDataImport.Resolution,
) error{OutOfMemory}!void {
    const gpa = wasm.base.comp.gpa;
    const ptr_size = @divExact(wasm.base.comp.root_mod.resolved_target.result.ptrBitWidth(), 8);
    const table_start = code.items.len;
    const data_index: DataSymbolIndex = .fromResolution(wasm, names_resolution);
    try code.ensureUnusedCapacity(gpa, @as(usize, ptr_size) * 2 * name_offs.len);
    try relocs.ensureUnusedCapacity(gpa, name_offs.len);
    for (name_offs) |off| {
        const name_len: u32 = @intCast(mem.findScalar(u8, name_bytes[off..], 0).?);
        const reloc_offset = output_offset + @as(u32, @intCast(code.items.len - table_start));
        switch (ptr_size) {
            4 => {
                @memset(code.addManyAsArrayAssumeCapacity(4), 0);
                mem.writeInt(u32, code.addManyAsArrayAssumeCapacity(4), name_len, .little);
            },
            8 => {
                @memset(code.addManyAsArrayAssumeCapacity(8), 0);
                mem.writeInt(u64, code.addManyAsArrayAssumeCapacity(8), @intCast(name_len), .little);
            },
            else => unreachable,
        }
        relocs.appendAssumeCapacity(.{
            .tag = if (ptr_size == 4) .memory_addr_i32 else .memory_addr_i64,
            .offset = reloc_offset,
            .pointee = .{ .data = data_index },
            .addend = @intCast(off),
        });
    }
}

fn emitRelocSection(
    wasm: *const Wasm,
    binary_bytes: *ArrayList(u8),
    section_index: u32,
    reloc_name: []const u8,
    relocs: []const Relocation,
    symbol_table_offsets: SymbolTableOffsets,
) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    const header_offset = try reserveCustomSectionHeader(gpa, binary_bytes);
    defer writeCustomSectionHeader(binary_bytes, header_offset);

    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(reloc_name.len)));
    try binary_bytes.appendSlice(gpa, reloc_name);

    try appendLeb128(gpa, binary_bytes, section_index);
    try appendLeb128(gpa, binary_bytes, @as(u32, @intCast(relocs.len)));

    for (relocs) |r| {
        try binary_bytes.append(gpa, @backingInt(r.tag));
        try appendLeb128(gpa, binary_bytes, r.offset);
        switch (r.tag) {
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
                const symbol_index: u32 = symbol_table_offsets.data + @backingInt(r.pointee.data);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .section_offset_i32 => {
                const symbol_index: u32 = symbol_table_offsets.section + r.pointee.section;
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .type_index_leb => {
                try appendLeb128(gpa, binary_bytes, @backingInt(r.pointee.type_index));
            },
            .function_offset_i32,
            .function_offset_i64,
            .function_index_leb,
            .function_index_i32,
            .table_index_sleb,
            .table_index_i32,
            .table_index_sleb64,
            .table_index_i64,
            .table_index_rel_sleb,
            .table_index_rel_sleb64,
            => {
                const symbol_index: u32 = symbol_table_offsets.function + @backingInt(r.pointee.function);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .global_index_leb, .global_index_i32 => {
                const symbol_index: u32 = switch (r.global_kind) {
                    .global => symbol_table_offsets.global + @backingInt(r.pointee.global),
                    .got_data => symbol_table_offsets.data + @backingInt(r.pointee.data),
                    .got_function => symbol_table_offsets.function + @backingInt(r.pointee.function),
                };
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .table_number_leb => {
                const symbol_index: u32 = symbol_table_offsets.table + @backingInt(r.pointee.table);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
            .event_index_leb => {
                const symbol_index: u32 = symbol_table_offsets.event + @backingInt(r.pointee.event);
                try appendLeb128(gpa, binary_bytes, symbol_index);
            },
        }
        switch (r.tag) {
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
            .function_offset_i32,
            .function_offset_i64,
            .section_offset_i32,
            => {
                try appendLeb128(gpa, binary_bytes, r.addend);
            },
            else => {},
        }
    }
}

fn processZcuRelocs(
    wasm: *const Wasm,
    out: *ArrayList(Relocation),
    output_offset: u32,
    input_offset: u32,
    relocs: Wasm.ZcuRelocation.Slice,
) !void {
    const gpa = wasm.base.comp.gpa;
    for (
        relocs.tags(wasm),
        relocs.pointees(wasm),
        relocs.offsets(wasm),
        relocs.addends(wasm),
    ) |tag, pointee, offset, addend| {
        const output_pointee: Relocation.Pointee = switch (pointee) {
            .function_nav => |nav_index| .{ .function = .fromIpNav(wasm, nav_index) },
            .function_name => |name| .{ .function = .fromSymbolName(wasm, name) },
            .tag_function => |ip_index| .{ .function = .fromTagIndexType(wasm, ip_index) },
            .data_uav => |ip_index| .{ .data = .fromUav(wasm, ip_index) },
            .data_nav => |nav_index| .{ .data = .fromNav(wasm, nav_index) },
            .data_resolution => |resolution| .{ .data = .fromResolution(wasm, resolution) },
            .stack_pointer => .{ .global = .fromSymbolName(wasm, wasm.preloaded_strings.__stack_pointer) },
            .tls_base => .{ .global = .fromSymbolName(wasm, wasm.preloaded_strings.__tls_base) },
            .memory_base => .{ .global = .fromSymbolName(wasm, wasm.preloaded_strings.__memory_base) },
            .table_base => .{ .global = .fromSymbolName(wasm, wasm.preloaded_strings.__table_base) },
            .got_nav => |nav_index| if (isFunctionNav(wasm, nav_index))
                .{ .function = .fromIpNav(wasm, nav_index) }
            else
                .{ .data = .fromNav(wasm, nav_index) },
            .type_index => |type_index| .{ .type_index = .fromTypeIndex(type_index, &wasm.flush_buffer) },
        };
        try out.append(gpa, .{
            .tag = tag,
            .offset = output_offset + (offset - input_offset),
            .pointee = output_pointee,
            .addend = addend,
            .global_kind = switch (pointee) {
                .got_nav => |nav_index| if (isFunctionNav(wasm, nav_index)) .got_function else .got_data,
                else => .global,
            },
        });
    }
}

fn processRelocs(
    wasm: *const Wasm,
    out: *ArrayList(Relocation),
    output_offset: u32,
    input_offset: u32,
    relocs: Wasm.ObjectRelocation.IterableSlice,
) !void {
    const gpa = wasm.base.comp.gpa;
    for (
        relocs.slice.tags(wasm),
        relocs.slice.pointees(wasm),
        relocs.slice.offsets(wasm),
        relocs.slice.addends(wasm),
    ) |tag, pointee, offset, addend| {
        if (offset >= relocs.end) break;
        const rebased_offset = output_offset + (offset - input_offset);
        try out.ensureUnusedCapacity(gpa, 1);
        switch (tag) {
            .function_index_i32 => out.appendAssumeCapacity(.{
                .tag = .function_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),
            .function_index_leb => out.appendAssumeCapacity(.{
                .tag = .function_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),
            .function_offset_i32,
            .function_offset_i64,
            .table_index_rel_sleb,
            .table_index_rel_sleb64,
            => out.appendAssumeCapacity(.{
                .tag = switch (tag) {
                    .function_offset_i32 => .function_offset_i32,
                    .function_offset_i64 => .function_offset_i64,
                    .table_index_rel_sleb => .table_index_rel_sleb,
                    .table_index_rel_sleb64 => .table_index_rel_sleb64,
                    else => unreachable,
                },
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_i32 => out.appendAssumeCapacity(.{
                .tag = .table_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_i64 => out.appendAssumeCapacity(.{
                .tag = .table_index_i64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_sleb => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),
            .table_index_sleb64 => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromObjectFunctionHandlingWeak(wasm, pointee.function) },
                .addend = addend,
            }),

            .function_import_index_i32 => out.appendAssumeCapacity(.{
                .tag = .function_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .function_import_index_leb => out.appendAssumeCapacity(.{
                .tag = .function_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .function_import_offset_i32,
            .function_import_offset_i64,
            .table_import_index_rel_sleb,
            .table_import_index_rel_sleb64,
            => out.appendAssumeCapacity(.{
                .tag = switch (tag) {
                    .function_import_offset_i32 => .function_offset_i32,
                    .function_import_offset_i64 => .function_offset_i64,
                    .table_import_index_rel_sleb => .table_index_rel_sleb,
                    .table_import_index_rel_sleb64 => .table_index_rel_sleb64,
                    else => unreachable,
                },
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .table_import_index_i32 => out.appendAssumeCapacity(.{
                .tag = .table_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .table_import_index_i64 => out.appendAssumeCapacity(.{
                .tag = .table_index_i64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .table_import_index_sleb => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .table_import_index_sleb64 => out.appendAssumeCapacity(.{
                .tag = .table_index_sleb64,
                .offset = rebased_offset,
                .pointee = .{ .function = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .global_index_i32 => out.appendAssumeCapacity(.{
                .tag = .global_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromObjectGlobalHandlingWeak(wasm, pointee.global) },
                .addend = addend,
            }),
            .global_index_leb => out.appendAssumeCapacity(.{
                .tag = .global_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromObjectGlobalHandlingWeak(wasm, pointee.global) },
                .addend = addend,
            }),

            .global_import_index_i32 => out.appendAssumeCapacity(.{
                .tag = .global_index_i32,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),
            .global_import_index_leb => out.appendAssumeCapacity(.{
                .tag = .global_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .global = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .memory_addr_i32,
            .memory_addr_i64,
            .memory_addr_leb,
            .memory_addr_leb64,
            .memory_addr_sleb,
            .memory_addr_sleb64,
            .memory_addr_tls_sleb,
            .memory_addr_tls_sleb64,
            .memory_addr_locrel_i32,
            .memory_addr_rel_sleb,
            .memory_addr_rel_sleb64,
            => out.appendAssumeCapacity(.{
                .tag = memoryRelocationType(tag),
                .offset = rebased_offset,
                .pointee = .{ .data = .fromObjectData(wasm, pointee.data) },
                .addend = addend,
            }),

            .memory_addr_import_i32,
            .memory_addr_import_i64,
            .memory_addr_import_leb,
            .memory_addr_import_leb64,
            .memory_addr_import_sleb,
            .memory_addr_import_sleb64,
            .memory_addr_import_locrel_i32,
            .memory_addr_import_rel_sleb,
            .memory_addr_import_rel_sleb64,
            .memory_addr_import_tls_sleb,
            .memory_addr_import_tls_sleb64,
            => out.appendAssumeCapacity(.{
                .tag = memoryRelocationType(tag),
                .offset = rebased_offset,
                .pointee = .{ .data = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            // `Object.parse` refuses it in code and data.
            .section_offset_i32 => unreachable,

            .table_number_leb => out.appendAssumeCapacity(.{
                .tag = .table_number_leb,
                .offset = rebased_offset,
                .pointee = .{ .table = .fromObjectTableHandlingWeak(wasm, pointee.table) },
                .addend = addend,
            }),
            .table_import_number_leb => out.appendAssumeCapacity(.{
                .tag = .table_number_leb,
                .offset = rebased_offset,
                .pointee = .{ .table = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .got_index_leb, .got_index_i32 => {
                const entry = pointee.got.entry(wasm);
                out.appendAssumeCapacity(.{
                    .tag = if (tag == .got_index_leb) .global_index_leb else .global_index_i32,
                    .offset = rebased_offset,
                    .pointee = switch (entry.kind) {
                        .data => .{ .data = .fromObjectData(wasm, entry.data()) },
                        .data_import => .{ .data = .fromSymbolName(wasm, entry.symbolName().?) },
                        .function => .{ .function = .fromObjectFunctionHandlingWeak(wasm, entry.function()) },
                        .function_import => .{ .function = .fromSymbolName(wasm, entry.symbolName().?) },
                    },
                    .addend = addend,
                    .global_kind = switch (entry.kind) {
                        .data, .data_import => .got_data,
                        .function, .function_import => .got_function,
                    },
                });
            },

            .event_index_leb => out.appendAssumeCapacity(.{
                .tag = .event_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .event = .fromObjectTagHandlingWeak(wasm, pointee.tag) },
                .addend = addend,
            }),
            .event_import_index_leb => out.appendAssumeCapacity(.{
                .tag = .event_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .event = .fromSymbolName(wasm, pointee.symbol_name) },
                .addend = addend,
            }),

            .type_index_leb => out.appendAssumeCapacity(.{
                .tag = .type_index_leb,
                .offset = rebased_offset,
                .pointee = .{ .type_index = .fromTypeIndex(pointee.type_index, &wasm.flush_buffer) },
                .addend = addend,
            }),
        }
    }
}

fn memoryRelocationType(tag: Wasm.ObjectRelocation.Tag) Object.RelocationType {
    return switch (tag) {
        .memory_addr_i32, .memory_addr_import_i32 => .memory_addr_i32,
        .memory_addr_i64, .memory_addr_import_i64 => .memory_addr_i64,
        .memory_addr_leb, .memory_addr_import_leb => .memory_addr_leb,
        .memory_addr_leb64, .memory_addr_import_leb64 => .memory_addr_leb64,
        .memory_addr_locrel_i32, .memory_addr_import_locrel_i32 => .memory_addr_locrel_i32,
        .memory_addr_rel_sleb, .memory_addr_import_rel_sleb => .memory_addr_rel_sleb,
        .memory_addr_rel_sleb64, .memory_addr_import_rel_sleb64 => .memory_addr_rel_sleb64,
        .memory_addr_sleb, .memory_addr_import_sleb => .memory_addr_sleb,
        .memory_addr_sleb64, .memory_addr_import_sleb64 => .memory_addr_sleb64,
        .memory_addr_tls_sleb, .memory_addr_import_tls_sleb => .memory_addr_tls_sleb,
        .memory_addr_tls_sleb64, .memory_addr_import_tls_sleb64 => .memory_addr_tls_sleb64,
        else => unreachable,
    };
}

/// `code_addr` is the address of `code` in memory, which only data has.
fn applyRelocs(
    code: []u8,
    code_offset: u32,
    code_addr: u32,
    relocs: Wasm.ObjectRelocation.IterableSlice,
    wasm: *const Wasm,
) void {
    const is_pic = wasm.isPic();
    for (
        relocs.slice.tags(wasm),
        relocs.slice.pointees(wasm),
        relocs.slice.offsets(wasm),
        relocs.slice.addends(wasm),
    ) |tag, pointee, offset, *addend| {
        if (offset >= relocs.end) break;
        // `__wasm_apply_data_relocs` writes these.
        if (is_pic and isAddressInData(tag)) continue;
        const sliced_code = code[offset - code_offset ..];
        switch (tag) {
            .function_index_i32 => reloc_u32_function(sliced_code, .fromObjectFunctionHandlingWeak(wasm, pointee.function)),
            .function_index_leb => reloc_leb_function(sliced_code, .fromObjectFunctionHandlingWeak(wasm, pointee.function)),
            // `Object.parse` refuses them in code and data.
            .function_offset_i32,
            .function_offset_i64,
            .function_import_offset_i32,
            .function_import_offset_i64,
            .section_offset_i32,
            => unreachable,
            .table_index_i32 => reloc_u32_table_index(sliced_code, .fromObjectFunctionHandlingWeak(wasm, pointee.function)),
            .table_index_i64 => reloc_u64_table_index(sliced_code, .fromObjectFunctionHandlingWeak(wasm, pointee.function)),
            // `__memory_base` is 0 and `__table_base` is 1.
            .table_index_rel_sleb => reloc_sleb_table_index(sliced_code, fromBase(.fromObjectFunctionHandlingWeak(wasm, pointee.function))),
            .table_index_rel_sleb64 => reloc_sleb64_table_index(sliced_code, fromBase(.fromObjectFunctionHandlingWeak(wasm, pointee.function))),
            .table_import_index_rel_sleb => reloc_sleb_table_index(sliced_code, fromBase(.fromSymbolName(wasm, pointee.symbol_name))),
            .table_import_index_rel_sleb64 => reloc_sleb64_table_index(sliced_code, fromBase(.fromSymbolName(wasm, pointee.symbol_name))),
            .memory_addr_rel_sleb => reloc_sleb_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_rel_sleb64 => reloc_sleb64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_import_rel_sleb => reloc_sleb_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_rel_sleb64 => reloc_sleb64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .got_index_leb => reloc_leb_global(sliced_code, .fromGot(wasm, pointee.got)),
            .got_index_i32 => reloc_u32_global(sliced_code, .fromGot(wasm, pointee.got)),
            .table_index_sleb => reloc_sleb_table_index(sliced_code, .fromObjectFunctionHandlingWeak(wasm, pointee.function)),
            .table_index_sleb64 => reloc_sleb64_table_index(sliced_code, .fromObjectFunctionHandlingWeak(wasm, pointee.function)),

            .function_import_index_i32 => reloc_u32_function(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .function_import_index_leb => reloc_leb_function(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .table_import_index_i32 => reloc_u32_table_index(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .table_import_index_i64 => reloc_u64_table_index(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .table_import_index_sleb => reloc_sleb_table_index(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .table_import_index_sleb64 => reloc_sleb64_table_index(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),

            .global_index_i32 => reloc_u32_global(sliced_code, .fromObjectGlobalHandlingWeak(wasm, pointee.global)),
            .global_index_leb => reloc_leb_global(sliced_code, .fromObjectGlobalHandlingWeak(wasm, pointee.global)),

            .global_import_index_i32 => reloc_u32_global(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),
            .global_import_index_leb => reloc_leb_global(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),

            .memory_addr_i32 => reloc_u32_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_i64 => reloc_u64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_leb => reloc_leb_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_leb64 => reloc_leb64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_locrel_i32 => reloc_i32_locrel(sliced_code, .fromObjectData(wasm, pointee.data, addend.*), code_addr + (offset - code_offset)),
            .memory_addr_sleb => reloc_sleb_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_sleb64 => reloc_sleb64_addr(sliced_code, .fromObjectData(wasm, pointee.data, addend.*)),
            .memory_addr_tls_sleb => reloc_sleb_addr(sliced_code, RelocAddr.fromObjectData(wasm, pointee.data, addend.*).threadLocal(wasm)),
            .memory_addr_tls_sleb64 => reloc_sleb64_addr(sliced_code, RelocAddr.fromObjectData(wasm, pointee.data, addend.*).threadLocal(wasm)),

            .memory_addr_import_i32 => reloc_u32_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_i64 => reloc_u64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_leb => reloc_leb_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_leb64 => reloc_leb64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_locrel_i32 => reloc_i32_locrel(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*), code_addr + (offset - code_offset)),
            .memory_addr_import_sleb => reloc_sleb_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_sleb64 => reloc_sleb64_addr(sliced_code, .fromSymbolName(wasm, pointee.symbol_name, addend.*)),
            .memory_addr_import_tls_sleb => reloc_sleb_addr(sliced_code, RelocAddr.fromSymbolName(wasm, pointee.symbol_name, addend.*).threadLocal(wasm)),
            .memory_addr_import_tls_sleb64 => reloc_sleb64_addr(sliced_code, RelocAddr.fromSymbolName(wasm, pointee.symbol_name, addend.*).threadLocal(wasm)),

            .table_number_leb => reloc_leb_table(sliced_code, .fromObjectTableHandlingWeak(wasm, pointee.table)),
            .table_import_number_leb => reloc_leb_table(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),

            .event_index_leb => reloc_leb_event(sliced_code, .fromObjectTagHandlingWeak(wasm, pointee.tag)),
            .event_import_index_leb => reloc_leb_event(sliced_code, .fromSymbolName(wasm, pointee.symbol_name)),

            .type_index_leb => reloc_leb_type(sliced_code, .fromTypeIndex(pointee.type_index, &wasm.flush_buffer)),
        }
    }
}

fn reloc_u32_table_index(code: []u8, i: IndirectFunctionTableIndex) void {
    mem.writeInt(u32, code[0..4], i.toAbi(), .little);
}

fn reloc_u64_table_index(code: []u8, i: IndirectFunctionTableIndex) void {
    mem.writeInt(u64, code[0..8], i.toAbi(), .little);
}

/// What code adds to `__table_base`.
fn fromBase(i: IndirectFunctionTableIndex) IndirectFunctionTableIndex {
    // One less, so that `toAbi` gives the index in the part of the table that the functions have. The
    // first of them comes out as null, with the same value of 0.
    return if (i == .null or @backingInt(i) == 0) .null else @fromBackingInt(@backingInt(i) - 1);
}

fn reloc_sleb_table_index(code: []u8, i: IndirectFunctionTableIndex) void {
    leb.writeFixed(5, code[0..5], .signed, i.toAbi());
}

fn reloc_sleb64_table_index(code: []u8, i: IndirectFunctionTableIndex) void {
    leb.writeFixed(10, code[0..10], .signed, i.toAbi());
}

fn reloc_u32_function(code: []u8, function: Wasm.OutputFunctionIndex) void {
    mem.writeInt(u32, code[0..4], @backingInt(function), .little);
}

fn reloc_leb_function(code: []u8, function: Wasm.OutputFunctionIndex) void {
    leb.writeFixed(5, code[0..5], .unsigned, @backingInt(function));
}

fn reloc_u32_global(code: []u8, global: Wasm.GlobalIndex) void {
    mem.writeInt(u32, code[0..4], @backingInt(global), .little);
}

fn reloc_leb_global(code: []u8, global: Wasm.GlobalIndex) void {
    leb.writeFixed(5, code[0..5], .unsigned, @backingInt(global));
}

const RelocAddr = struct {
    addr: u32,

    fn fromObjectData(wasm: *const Wasm, i: Wasm.ObjectData.Index, addend: i32) RelocAddr {
        return fromDataLoc(&wasm.flush_buffer, .fromObjectDataIndex(wasm, i), addend);
    }

    fn fromSymbolName(wasm: *const Wasm, name: String, addend: i32) RelocAddr {
        const flush = &wasm.flush_buffer;
        if (wasm.object_data_imports.getPtr(name)) |import| {
            if (import.resolution != .unresolved) {
                if (import.resolution == .__undefined_weak) return .{ .addr = 0 };
                if (wasm.syntheticDataAddr(import.resolution)) |addr| {
                    return fromAddr(addr, addend);
                }
                return fromDataLoc(flush, import.resolution.dataLoc(wasm), addend);
            }
        }
        if (flush.data_exports.get(name)) |symbol| {
            return fromDataLoc(flush, symbol.resolution.dataLoc(wasm), addend);
        }
        if (wasm.data_imports.get(name)) |id| {
            return fromDataLoc(flush, .fromDataImportId(wasm, id), addend);
        }
        unreachable;
    }

    fn fromDataLoc(flush: *const Flush, data_loc: Wasm.DataLoc, addend: i32) RelocAddr {
        return fromAddr(flush.data_segments.get(data_loc.segment).? + data_loc.offset, addend);
    }

    fn fromAddr(addr: u32, addend: i32) RelocAddr {
        return .{ .addr = @intCast(@as(i64, addr) + addend) };
    }

    /// The offset in the thread-local data, which the program adds to `__tls_base`.
    fn threadLocal(ra: RelocAddr, wasm: *const Wasm) RelocAddr {
        return .{ .addr = ra.addr -% (wasm.flush_buffer.virtual_addrs.tls_start orelse 0) };
    }
};

fn reloc_u32_addr(code: []u8, ra: RelocAddr) void {
    mem.writeInt(u32, code[0..4], ra.addr, .little);
}

/// Relative to the location itself.
fn reloc_i32_locrel(code: []u8, ra: RelocAddr, location: u32) void {
    mem.writeInt(u32, code[0..4], ra.addr -% location, .little);
}

fn reloc_u64_addr(code: []u8, ra: RelocAddr) void {
    mem.writeInt(u64, code[0..8], ra.addr, .little);
}

fn reloc_leb_addr(code: []u8, ra: RelocAddr) void {
    leb.writeFixed(5, code[0..5], .unsigned, ra.addr);
}

fn reloc_leb64_addr(code: []u8, ra: RelocAddr) void {
    leb.writeFixed(10, code[0..10], .unsigned, ra.addr);
}

fn reloc_sleb_addr(code: []u8, ra: RelocAddr) void {
    leb.writeFixed(5, code[0..5], .signed, ra.addr);
}

fn reloc_sleb64_addr(code: []u8, ra: RelocAddr) void {
    leb.writeFixed(10, code[0..10], .signed, ra.addr);
}

fn reloc_leb_table(code: []u8, table: Wasm.TableIndex) void {
    leb.writeFixed(5, code[0..5], .unsigned, @backingInt(table));
}

fn reloc_leb_event(code: []u8, tag: Wasm.OutputTagIndex) void {
    leb.writeFixed(5, code[0..5], .unsigned, @backingInt(tag));
}

fn reloc_leb_type(code: []u8, index: FuncTypeIndex) void {
    leb.writeFixed(5, code[0..5], .unsigned, @backingInt(index));
}

fn emitCallCtorsFunction(wasm: *const Wasm, binary_bytes: *ArrayList(u8)) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;

    try binary_bytes.ensureUnusedCapacity(gpa, 5 + 1);
    appendReservedUleb32(binary_bytes, 0); // no locals

    for (wasm.flush_buffer.sorted_init_funcs.items) |init_func| {
        const func = init_func.function_index.ptr(wasm);
        const ty = func.type_index.ptr(wasm);
        const n_returns = ty.returns.slice(wasm).len;

        // Call function by its function index
        try binary_bytes.ensureUnusedCapacity(gpa, 1 + 5 + n_returns + 1);
        const call_index: Wasm.OutputFunctionIndex = .fromObjectFunction(wasm, init_func.function_index);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
        appendReservedUleb32(binary_bytes, @backingInt(call_index));

        // drop all returned values from the stack as __wasm_call_ctors has no return value
        binary_bytes.appendNTimesAssumeCapacity(@backingInt(std.wasm.Opcode.drop), n_returns);
    }

    binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end)); // end function body
}

fn emitInitMemoryFunction(wasm: *const Wasm, binary_bytes: *ArrayList(u8)) Allocator.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const shared_memory = comp.config.shared_memory;
    const virtual_addrs = &wasm.flush_buffer.virtual_addrs;
    const is64 = wasm.pointerValtype() == .i64;

    // Passive segments are used to avoid memory being reinitialized on each
    // thread's instantiation. These passive segments are initialized and
    // dropped in __wasm_init_memory, which is registered as the start function
    // We also initialize bss segments (using memory.fill) as part of this
    // function.
    assert(wasm.any_passive_inits);

    try binary_bytes.ensureUnusedCapacity(gpa, 5 + 1);
    appendReservedUleb32(binary_bytes, 0); // no locals

    if (virtual_addrs.init_memory_flag) |flag_address| {
        assert(shared_memory);
        try binary_bytes.ensureUnusedCapacity(gpa, 2 * 3 + 6 * 3 + 1 + 6 * 3 + 1 + 5 * 4 + 1 + 1);
        // destination blocks
        // based on values we jump to corresponding label
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block)); // $drop
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block)); // $wait
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block)); // $init
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        // atomically check
        appendAddressConst(binary_bytes, flag_address, is64);
        appendReservedI32Const(binary_bytes, 0);
        appendReservedI32Const(binary_bytes, 1);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.i32_atomic_rmw_cmpxchg));
        appendReservedUleb32(binary_bytes, 2); // alignment
        appendReservedUleb32(binary_bytes, 0); // offset

        // based on the value from the atomic check, jump to the label.
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_table));
        appendReservedUleb32(binary_bytes, 2); // length of the table (we have 3 blocks but because of the mandatory default the length is 2).
        appendReservedUleb32(binary_bytes, 0); // $init
        appendReservedUleb32(binary_bytes, 1); // $wait
        appendReservedUleb32(binary_bytes, 2); // $drop
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
    }

    const segment_groups = wasm.flush_buffer.data_segment_groups.items;
    for (segment_groups, 0..) |group, segment_index| {
        const segment = group.first_segment;
        if (!segment.isPassive(wasm)) continue;

        const start_addr = wasm.flush_buffer.data_segments.get(segment).?;
        const segment_size: u32 = group.end_addr - start_addr;

        try binary_bytes.ensureUnusedCapacity(gpa, 6 + 6 + 1 + 5 + 6 + 6 + 1 + 6 * 2 + 1 + 1);

        // For passive BSS segments we can simply issue a memory.fill(0). For
        // non-BSS segments we do a memory.init. Both instructions take as
        // their first argument the destination address.
        appendAddressConst(binary_bytes, start_addr, is64);

        if (shared_memory and segment.isTls(wasm)) {
            // When we initialize the TLS segment we also set the `__tls_base`
            // global.  This allows the runtime to use this static copy of the
            // TLS data for the first/main thread.
            appendAddressConst(binary_bytes, start_addr, is64);
            binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
            appendReservedUleb32(binary_bytes, @backingInt(Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?));
        }

        appendReservedI32Const(binary_bytes, 0);
        // How much of a segment there is has 32 bits, unlike a size of memory.
        appendAddressConst(binary_bytes, segment_size, is64 and segment.isBss(wasm) and !segment.isTls(wasm));
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
        if (segment.isBss(wasm) and !segment.isTls(wasm)) {
            // fill bss segment with zeroes
            appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.memory_fill));
        } else {
            // initialize the segment
            appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.memory_init));
            appendReservedUleb32(binary_bytes, @intCast(segment_index));
        }
        binary_bytes.appendAssumeCapacity(0); // memory index immediate
    }

    if (virtual_addrs.bss) |bss| {
        try binary_bytes.ensureUnusedCapacity(gpa, 6 * 3 + 1 + 5 + 1);
        appendAddressConst(binary_bytes, bss.start, is64);
        appendReservedI32Const(binary_bytes, 0);
        appendAddressConst(binary_bytes, bss.end - bss.start, is64); // the size is one of memory
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.memory_fill));
        binary_bytes.appendAssumeCapacity(0); // memory index immediate
    }

    if (virtual_addrs.init_memory_flag) |flag_address| {
        assert(shared_memory);
        try binary_bytes.ensureUnusedCapacity(gpa, 6 + 6 + 1 + 3 * 5 + 6 + 1 + 5 + 1 + 3 * 5 + 1 + 1 + 5 + 1 + 6 * 2 + 1 + 5 + 1 + 3 * 5 + 1 + 1 + 1);
        // we set the init memory flag to value '2'
        appendAddressConst(binary_bytes, flag_address, is64);
        appendReservedI32Const(binary_bytes, 2);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.i32_atomic_store));
        appendReservedUleb32(binary_bytes, @as(u32, 2)); // alignment
        appendReservedUleb32(binary_bytes, @as(u32, 0)); // offset

        // notify any waiters for segment initialization completion
        appendAddressConst(binary_bytes, flag_address, is64);
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_const));
        appendReservedLeb128(binary_bytes, @as(i32, -1)); // number of waiters
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.memory_atomic_notify));
        appendReservedUleb32(binary_bytes, @as(u32, 2)); // alignment
        appendReservedUleb32(binary_bytes, @as(u32, 0)); // offset
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.drop));

        // branch and drop segments
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br));
        appendReservedUleb32(binary_bytes, @as(u32, 1));

        // wait for thread to initialize memory segments
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end)); // end $wait
        appendAddressConst(binary_bytes, flag_address, is64);
        appendReservedI32Const(binary_bytes, 1); // expected flag value
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_const));
        appendReservedLeb128(binary_bytes, @as(i64, -1)); // timeout
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.atomics_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.AtomicsOpcode.memory_atomic_wait32));
        appendReservedUleb32(binary_bytes, @as(u32, 2)); // alignment
        appendReservedUleb32(binary_bytes, @as(u32, 0)); // offset
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.drop));

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end)); // end $drop
    }

    for (segment_groups, 0..) |group, segment_index| {
        const segment = group.first_segment;
        if (!segment.isPassive(wasm)) continue;
        if (segment.isBss(wasm)) continue;
        // The TLS region should not be dropped since its is needed
        // during the initialization of each thread (__wasm_init_tls).
        if (shared_memory and segment.isTls(wasm)) continue;

        try binary_bytes.ensureUnusedCapacity(gpa, 1 + 5 + 5 + 1);

        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
        appendReservedUleb32(binary_bytes, @backingInt(std.wasm.MiscOpcode.data_drop));
        appendReservedUleb32(binary_bytes, @intCast(segment_index));
    }

    // End of the function body
    binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

fn emitInitTlsFunction(wasm: *const Wasm, bytes: *ArrayList(u8)) Allocator.Error!void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;

    try bytes.ensureUnusedCapacity(gpa, 5 * 10 + 8);

    appendReservedUleb32(bytes, 0); // no locals

    // If there's a TLS segment, initialize it during runtime using the bulk-memory feature
    // TLS segment is always the first one due to how we sort the data segments.
    const data_segments = wasm.flush_buffer.data_segments.keys();
    if (comp.config.shared_memory and data_segments.len > 0 and data_segments[0].isTls(wasm)) {
        const start_addr = wasm.flush_buffer.data_segments.values()[0];
        const end_addr = wasm.flush_buffer.data_segment_groups.items[0].end_addr;
        const group_size = end_addr - start_addr;
        const data_segment_index = 0;

        const param_local: u32 = 0;

        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
        appendReservedUleb32(bytes, param_local);

        const tls_base_global_index = Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?;
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
        appendReservedUleb32(bytes, @backingInt(tls_base_global_index));

        // load stack values for the bulk-memory operation
        {
            bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
            appendReservedUleb32(bytes, param_local);

            appendReservedI32Const(bytes, 0); // offset in the segment
            appendReservedI32Const(bytes, group_size);
        }

        // perform the bulk-memory operation to initialize the data segment
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.misc_prefix));
        appendReservedUleb32(bytes, @backingInt(std.wasm.MiscOpcode.memory_init));
        // segment immediate
        appendReservedUleb32(bytes, data_segment_index);
        // memory index immediate (always 0)
        appendReservedUleb32(bytes, 0);
    }

    // If we have to perform any TLS relocations, call the corresponding function
    // which performs all runtime TLS relocations. This is a synthetic function,
    // generated by the linker.
    if (wasm.functions.getIndex(.__wasm_apply_global_tls_relocs)) |function_index| {
        const output_function_index: Wasm.OutputFunctionIndex = .fromFunctionIndex(wasm, @fromBackingInt(@intCast(function_index)));
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
        appendReservedUleb32(bytes, @backingInt(output_function_index));
    }

    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

fn gotValue(wasm: *const Wasm, i: Wasm.GotIndex) u32 {
    const entry = i.entry(wasm);
    return switch (entry.kind) {
        .data => RelocAddr.fromObjectData(wasm, entry.data(), 0).addr,
        .data_import => RelocAddr.fromSymbolName(wasm, entry.symbolName().?, 0).addr,
        .function => IndirectFunctionTableIndex.fromObjectFunctionHandlingWeak(wasm, entry.function()).toAbi(),
        .function_import => IndirectFunctionTableIndex.fromSymbolName(wasm, entry.symbolName().?).toAbi(),
    };
}

/// Every thread computes the addresses of its thread-local variables from its `__tls_base`.
fn emitApplyGlobalTlsRelocsFunction(wasm: *const Wasm, bytes: *ArrayList(u8), is64: bool) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    const tls_start = wasm.flush_buffer.virtual_addrs.tls_start.?;
    const tls_base = Wasm.GlobalIndex.fromResolution(wasm, .__tls_base).?;

    try appendLeb128(gpa, bytes, @as(u32, 0)); // no locals
    for (wasm.globals.keys()) |global| switch (global.unpack(wasm)) {
        .got => |i| {
            if (!i.isTls(wasm)) continue;
            try bytes.ensureUnusedCapacity(gpa, 3 * 11 + 1);
            bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
            appendReservedUleb32(bytes, @backingInt(tls_base));
            const offset = gotValue(wasm, i) - tls_start;
            appendAddressConst(bytes, offset, is64);
            if (is64) {
                bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_add));
            } else {
                bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_add));
            }
            bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
            appendReservedUleb32(bytes, @backingInt(Wasm.GlobalIndex.fromResolution(wasm, global).?));
        },
        else => {},
    };
    try bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

/// The functions, globals and addresses that only the linker can provide, where the command line exports
/// them (`--export=__heap_base`) or Sig code refers to them (`__wasm_init_tls` in `std.Thread`). For
/// objects it happens when their references are marked.
fn defineLinkerSymbols(f: *Flush, wasm: *Wasm) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const names = &wasm.preloaded_strings;

    var i: usize = 0;
    while (i < f.function_imports.entries.len) {
        const name = f.function_imports.keys()[i];
        const resolution = try defineLinkerFunction(wasm, name) orelse {
            i += 1;
            continue;
        };
        const type_index = f.function_imports.values()[i].functionType(wasm);
        if (type_index != resolution.typeIndex(wasm)) return comp.link_diags.fail(
            "synthetic function {s} imported with incorrect signature {f}, expected {f}",
            .{ name.slice(wasm), type_index.fmt(wasm), resolution.typeIndex(wasm).fmt(wasm) },
        );
        try wasm.hidden_function_exports.put(gpa, name, Wasm.FunctionIndex.fromResolution(wasm, resolution).?);
        f.function_imports.swapRemoveAt(i);
    }

    i = 0;
    while (i < f.missing_exports.entries.len) {
        const name = f.missing_exports.keys()[i];
        const opt_global: ?Wasm.GlobalImport.Resolution = if (wasm.isPic())
            null
        else if (name == names.__stack_pointer)
            .__stack_pointer
        else if (name == names.__tls_base)
            .__tls_base
        else if (name == names.__tls_size)
            .__tls_size
        else if (name == names.__tls_align)
            .__tls_align
        else
            null;
        if (opt_global) |resolution| {
            const gop = try wasm.globals.getOrPut(gpa, resolution);
            try wasm.global_exports.append(gpa, .{
                .name = name,
                .global_index = @fromBackingInt(@intCast(gop.index)),
            });
        } else if (try defineLinkerFunction(wasm, name)) |resolution| {
            try wasm.function_exports.put(gpa, name, Wasm.FunctionIndex.fromResolution(wasm, resolution).?);
        } else if (wasm.syntheticData(name) != null) {
            try f.exported_linker_data.append(gpa, name);
        } else {
            i += 1;
            continue;
        }
        f.missing_exports.swapRemoveAt(i);
    }
}

fn defineLinkerFunction(wasm: *Wasm, name: String) !?Wasm.FunctionImport.Resolution {
    const gpa = wasm.base.comp.gpa;
    if (name == wasm.preloaded_strings.__wasm_call_ctors) {
        try wasm.functions.ensureUnusedCapacity(gpa, 1);
        try wasm.addFunction(.__wasm_call_ctors, &.{}, &.{});
        return .__wasm_call_ctors;
    }
    if (name == wasm.preloaded_strings.__wasm_init_tls and wasm.base.comp.config.shared_memory) {
        try wasm.functions.ensureUnusedCapacity(gpa, 1);
        try wasm.addFunction(.__wasm_init_tls, &.{wasm.pointerValtype()}, &.{});
        return .__wasm_init_tls;
    }
    return null;
}

/// Objects have constructors, but nothing in the program calls `__wasm_call_ctors` and the host cannot
/// either. Then every call from the host is a program of its own, as the one of `_start` is: it runs the
/// constructors, the function and what there is to do at the end.
fn addCommandExports(f: *Flush, wasm: *Wasm) !void {
    const gpa = wasm.base.comp.gpa;
    for (wasm.function_exports.keys(), wasm.function_exports.values()) |name, index| {
        const function = index.ptr(wasm).*;
        switch (function.unpack(wasm)) {
            .object_function, .zcu_func => {},
            else => continue,
        }
        const symbol_name = try gpa.print("{s}.command_export", .{name.slice(wasm)});
        defer gpa.free(symbol_name);
        try f.command_exports.put(gpa, name, .{
            .function = function,
            .symbol_name = try wasm.internString(symbol_name),
        });
    }
    for (0..f.command_exports.entries.len) |i| {
        try wasm.functions.put(gpa, .pack(wasm, .{ .command_export = @fromBackingInt(@intCast(i)) }), {});
    }
}

fn emitCommandExport(wasm: *Wasm, binary_bytes: *ArrayList(u8), command_export: CommandExport) !void {
    const gpa = wasm.base.comp.gpa;
    const params_len = command_export.function.typeIndex(wasm).ptr(wasm).params.slice(wasm).len;
    const dtors: ?Wasm.OutputFunctionIndex = dtors: {
        const import = wasm.object_function_imports.getPtr(wasm.preloaded_strings.__wasm_call_dtors) orelse break :dtors null;
        if (import.resolution == .unresolved) break :dtors null;
        break :dtors Wasm.OutputFunctionIndex.fromResolution(wasm, import.resolution);
    };

    try binary_bytes.ensureUnusedCapacity(gpa, 5 + 3 * (1 + 5) + params_len * (1 + 5) + 1);
    appendReservedUleb32(binary_bytes, 0); // no locals
    binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
    appendReservedUleb32(binary_bytes, @backingInt(Wasm.OutputFunctionIndex.fromResolution(wasm, .__wasm_call_ctors).?));
    for (0..params_len) |param| {
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
        appendReservedUleb32(binary_bytes, @intCast(param));
    }
    binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
    appendReservedUleb32(binary_bytes, @backingInt(Wasm.OutputFunctionIndex.fromResolution(wasm, command_export.function).?));
    // What the function returns stays on the operand stack.
    if (dtors) |index| {
        binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.call));
        appendReservedUleb32(binary_bytes, @backingInt(index));
    }
    binary_bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

/// Sig code calls pointers through table 0, whatever other tables the objects have.
fn orderTables(wasm: *Wasm) !void {
    const name = wasm.preloaded_strings.__indirect_function_table;
    if (wasm.table_imports.getIndex(name)) |index| {
        if (index == 0) return;
        wasm.table_imports.sortUnstable(@as(FirstTable(String), .{ .keys = wasm.table_imports.keys(), .first = name }));
    } else if (wasm.tables.getIndex(.__indirect_function_table)) |index| {
        if (wasm.table_imports.entries.len != 0) return wasm.base.comp.link_diags.fail(
            "objects import the table '{s}', which would take the place of the table of functions; '--import-table' avoids it",
            .{wasm.table_imports.keys()[0].slice(wasm)},
        );
        if (index == 0) return;
        const Resolution = Wasm.TableImport.Resolution;
        wasm.tables.sortUnstable(@as(FirstTable(Resolution), .{
            .keys = wasm.tables.keys(),
            .first = .__indirect_function_table,
        }));
    }
}

fn FirstTable(comptime Key: type) type {
    return struct {
        keys: []const Key,
        first: Key,

        pub fn lessThan(ctx: @This(), lhs: usize, rhs: usize) bool {
            const lhs_key = ctx.keys[lhs];
            const rhs_key = ctx.keys[rhs];
            if (lhs_key == ctx.first or rhs_key == ctx.first) return rhs_key != ctx.first;
            return @backingInt(lhs_key) < @backingInt(rhs_key);
        }
    };
}

/// `--print-gc-sections`: what the objects define and the output does not have. Objects of archives that
/// nothing needs do not count.
fn printGcSections(wasm: *Wasm) !void {
    const io = wasm.base.comp.io;
    var buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &buffer);
    const w = &stdout_writer.interface;
    for (wasm.object_functions.items, 0..) |*function, i| {
        const object = function.object_index.ptr(wasm);
        if (!object.is_included) continue;
        if (wasm.functions.contains(.fromObjectFunction(wasm, @fromBackingInt(@intCast(i))))) continue;
        try printGcSection(w, wasm, object, function.name);
    }
    for (wasm.object_globals.items, 0..) |*global, i| {
        const object = global.object_index.ptr(wasm);
        if (!object.is_included) continue;
        if (wasm.globals.contains(.fromObjectGlobal(wasm, @fromBackingInt(@intCast(i))))) continue;
        try printGcSection(w, wasm, object, global.name);
    }
    for (wasm.object_data_segments.items) |*segment| {
        const object = segment.object_index.ptr(wasm);
        if (!object.is_included or segment.flags.alive) continue;
        try printGcSection(w, wasm, object, segment.name);
    }
    try w.flush();
}

fn printGcSection(w: *std.Io.Writer, wasm: *const Wasm, object: *const Object, name: Wasm.OptionalString) !void {
    try w.print("removing unused section {f}", .{object.path});
    if (object.archive_member_name.slice(wasm)) |member| try w.print("({s})", .{member});
    try w.print(":({s})\n", .{name.slice(wasm) orelse ""});
}

fn checkAddress(diags: *link.Diags, addr: u64) error{AlreadyReported}!void {
    if (addr > std.math.maxInt(u32)) return diags.fail(
        "the stack and the data do not fit into 4 GiB of memory",
        .{},
    );
}

fn exportSynthetic(wasm: *Wasm, comptime resolution: Wasm.FunctionImport.Resolution) !void {
    const index: Wasm.FunctionIndex = @fromBackingInt(@intCast(wasm.functions.getIndex(resolution).?));
    const name = @field(wasm.preloaded_strings, @tagName(resolution));
    try wasm.function_exports.put(wasm.base.comp.gpa, name, index);
}

fn collectExportedData(f: *Flush, wasm: *Wasm) !void {
    const comp = wasm.base.comp;
    const all = wasm.exportsAll();
    for (wasm.object_data_imports.keys(), wasm.object_data_imports.values()) |name, *import| {
        if (!import.flags.alive or import.flags.binding == .local) continue;
        if (!import.flags.exported and (!all or import.flags.visibility_hidden)) continue;
        const data = switch (import.resolution.unpack(wasm)) {
            .object => |i| i,
            else => continue,
        };
        // Each thread has another address.
        if (comp.config.shared_memory and data.ptr(wasm).flags.tls) continue;
        try f.exported_data.append(comp.gpa, .{
            .name = name,
            .addr = RelocAddr.fromObjectData(wasm, data, 0).addr,
        });
    }
    for (f.exported_linker_data.items) |name| {
        const resolution = wasm.syntheticData(name).?;
        try f.exported_data.append(comp.gpa, .{ .name = name, .addr = wasm.syntheticDataAddr(resolution).? });
    }
    for (f.data_exports.keys(), f.data_exports.values()) |name, symbol| {
        if (!symbol.flags.exported) continue;
        try f.exported_data.append(comp.gpa, .{
            .name = name,
            .addr = RelocAddr.fromDataLoc(f, symbol.resolution.dataLoc(wasm), 0).addr,
        });
    }
}

fn isFunctionNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index) bool {
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    return ip.isFunctionType(ip.getNav(nav_index).resolved.?.type);
}

/// The symbol of something that Sig code only declares. A function that is said to be in a module has
/// no address there; it gets a place in the table of this module.
fn externName(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?String {
    const ip = &wasm.base.comp.zcu.?.intern_pool;
    const ext = switch (ip.indexToKey(ip.getNav(nav_index).resolved.?.value)) {
        .@"extern" => |ext| ext,
        else => return null,
    };
    if (isFunctionNav(wasm, nav_index)) if (ext.lib_name.toSlice(ip)) |lib_name| {
        if (!mem.eql(u8, lib_name, "c")) return null;
    };
    return wasm.imports.get(ext.owner_nav);
}

/// The symbol whose address is in a global because another module defines it.
fn importedAddress(wasm: *const Wasm, nav_index: InternPool.Nav.Index) ?String {
    const name = externName(wasm, nav_index) orelse return null;
    const id = wasm.flush_buffer.global_imports.get(name) orelse return null;
    return switch (id.unpack(wasm)) {
        .got => name,
        else => null,
    };
}

/// Decides for position-independent output with Sig code which addresses come from other modules, now
/// that everything defined here is known.
fn resolvePicAddresses(f: *Flush, wasm: *Wasm) !void {
    const gpa = wasm.base.comp.gpa;

    // Those of objects that Sig code defines are of this module.
    var i: usize = 0;
    while (i < f.global_imports.entries.len) {
        const name = f.global_imports.keys()[i];
        const got = switch (f.global_imports.values()[i].unpack(wasm)) {
            .got => |got| got,
            else => {
                i += 1;
                continue;
            },
        };
        const is_defined = switch (got.entry(wasm).kind) {
            .data_import => f.data_exports.contains(name),
            .function_import => Wasm.FunctionIndex.fromSymbolName(wasm, name) != null,
            .data, .function => unreachable, // these are not imported
        };
        if (!is_defined) {
            i += 1;
            continue;
        }
        if (got.entry(wasm).kind == .function_import) {
            try wasm.object_indirect_function_import_set.put(gpa, name, {});
        }
        try wasm.globals.put(gpa, .pack(wasm, .{ .got = got }), {});
        f.global_imports.swapRemoveAt(i);
    }

    for (f.data_imports.keys()) |name| {
        if (wasm.syntheticData(name) != null) continue; // `Wasm.navAddr` knows it
        try importAddress(f, wasm, .data_import, name);
    }
    for (wasm.zcu_indirect_function_set.keys()) |nav_index| {
        const name = externName(wasm, nav_index) orelse continue;
        if (f.function_imports.contains(name)) try importAddress(f, wasm, .function_import, name);
    }
}

fn importAddress(f: *Flush, wasm: *Wasm, kind: @FieldType(Wasm.GotEntry, "kind"), name: String) !void {
    const gpa = wasm.base.comp.gpa;
    const gop = try wasm.got.getOrPut(gpa, .{ .kind = kind, .value = @backingInt(name) });
    try f.global_imports.put(gpa, name, .pack(.{ .got = @fromBackingInt(@intCast(gop.index)) }, wasm));
}

/// What a program needs to know to load the module: how much memory and room in the table to give it.
fn emitDylinkSection(f: *Flush, wasm: *Wasm, bytes: *ArrayList(u8)) !void {
    const gpa = wasm.base.comp.gpa;
    const header_offset = try reserveCustomSectionHeader(gpa, bytes);
    defer writeCustomSectionHeader(bytes, header_offset);
    try appendString(gpa, bytes, "dylink.0");

    const mem_info = 1;
    const needed = 2;
    const import_info = 4;

    {
        const sub_offset = try reserveCustomSectionHeader(gpa, bytes);
        defer replaceHeader(bytes, sub_offset, mem_info);
        var alignment: Alignment = .@"1";
        for (f.data_segments.keys()) |segment| alignment = alignment.maxStrict(segment.alignment(wasm));
        try appendLeb128(gpa, bytes, f.virtual_addrs.data_end);
        try appendLeb128(gpa, bytes, @as(u32, alignment.toLog2Units()));
        try appendLeb128(gpa, bytes, @as(u32, @intCast(f.indirect_function_table.entries.len)));
        try appendLeb128(gpa, bytes, @as(u32, 0)); // alignment in the table
    }

    if (wasm.needed_libraries.items.len > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, bytes);
        defer replaceHeader(bytes, sub_offset, needed);
        try appendLeb128(gpa, bytes, @as(u32, @intCast(wasm.needed_libraries.items.len)));
        for (wasm.needed_libraries.items) |name| try appendString(gpa, bytes, name.slice(wasm));
    }

    // Imports that may stay without a definition.
    var weak_len: u32 = 0;
    for (f.function_imports.values()) |id| weak_len += @intFromBool(id.flags(wasm).binding == .weak);
    for (f.global_imports.values()) |id| weak_len += @intFromBool(id.flags(wasm).binding == .weak);
    if (weak_len > 0) {
        const sub_offset = try reserveCustomSectionHeader(gpa, bytes);
        defer replaceHeader(bytes, sub_offset, import_info);
        try appendLeb128(gpa, bytes, weak_len);
        inline for (.{ &f.function_imports, &f.global_imports }) |imports| {
            for (imports.values()) |id| {
                const flags = id.flags(wasm);
                if (flags.binding != .weak) continue;
                const module_name = id.moduleName(wasm).unwrap() orelse wasm.preloaded_strings.env;
                try appendString(gpa, bytes, module_name.slice(wasm));
                try appendString(gpa, bytes, id.importName(wasm).slice(wasm));
                try appendLeb128(gpa, bytes, flags.toAbiInteger());
            }
        }
    }
}

fn baseInit(wasm: *const Wasm, comptime base: Wasm.GlobalImportId) std.wasm.InitExpression {
    return .{ .global_get = baseIndex(wasm, base) };
}

fn baseIndex(wasm: *const Wasm, comptime base: Wasm.GlobalImportId) u32 {
    const name = @field(wasm.preloaded_strings, @tagName(base));
    return @intCast(wasm.flush_buffer.global_imports.getIndex(name).?);
}

/// Whether the value of a global has to be computed when position-independent output is loaded.
fn isRelocatedGlobal(wasm: *const Wasm, global: Wasm.GlobalImport.Resolution) bool {
    return switch (global.unpack(wasm)) {
        .got, .__tls_base => true,
        else => false,
    };
}

/// The start function of position-independent output.
fn emitApplyGlobalRelocsFunction(wasm: *const Wasm, bytes: *ArrayList(u8), is64: bool) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    try appendLeb128(gpa, bytes, @as(u32, 0)); // no locals
    for (wasm.globals.keys()) |global| {
        if (!isRelocatedGlobal(wasm, global)) continue;
        try bytes.ensureUnusedCapacity(gpa, max_address_code_size + 1 + 5);
        switch (global.unpack(wasm)) {
            .got => |i| {
                const entry = i.entry(wasm);
                switch (entry.kind) {
                    .data => emitAddress(wasm, bytes, .{ .memory = RelocAddr.fromObjectData(wasm, entry.data(), 0).addr }, is64),
                    .data_import => emitAddress(wasm, bytes, .{
                        .memory = RelocAddr.fromSymbolName(wasm, entry.symbolName().?, 0).addr,
                    }, is64),
                    .function => emitAddress(wasm, bytes, .{
                        .table = .fromObjectFunctionHandlingWeak(wasm, entry.function()),
                    }, is64),
                    .function_import => emitAddress(wasm, bytes, .{
                        .table = .fromSymbolName(wasm, entry.symbolName().?),
                    }, is64),
                }
            },
            .__tls_base => emitAddress(wasm, bytes, .{
                .memory = wasm.flush_buffer.virtual_addrs.tls_base orelse 0,
            }, is64),
            else => unreachable,
        }
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_set));
        appendReservedUleb32(bytes, @backingInt(Wasm.GlobalIndex.fromResolution(wasm, global).?));
    }
    try bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

pub const Address = union(enum) {
    /// Relative to `__memory_base`.
    memory: u32,
    /// Relative to `__table_base`.
    table: IndirectFunctionTableIndex,
    /// In a global that whoever loads the module sets.
    imported: struct { name: String, addend: i32 = 0 },

    pub fn fromNav(wasm: *const Wasm, nav_index: InternPool.Nav.Index, addend: i32) Address {
        if (importedAddress(wasm, nav_index)) |name| return .{ .imported = .{ .name = name, .addend = addend } };
        if (isFunctionNav(wasm, nav_index)) {
            assert(addend == 0);
            return .{ .table = .fromIpNav(wasm, nav_index) };
        }
        return .{ .memory = RelocAddr.fromAddr(wasm.navAddr(nav_index), addend).addr };
    }
};

/// Two instructions with an immediate operand, and one without.
pub const max_address_code_size = 2 * (1 + 10) + 1;

pub fn emitAddress(wasm: *const Wasm, bytes: *ArrayList(u8), address: Address, is64: bool) void {
    const global: u32, const offset: i64 = switch (address) {
        .memory => |addr| .{ baseIndex(wasm, .__memory_base), addr },
        .table => |i| .{ baseIndex(wasm, .__table_base), @backingInt(i) },
        .imported => |imported| .{
            @intCast(wasm.flush_buffer.global_imports.getIndex(imported.name).?),
            imported.addend,
        },
    };
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
    appendReservedUleb32(bytes, global);
    if (offset == 0) return;
    if (is64) {
        appendReservedI64Const(bytes, @bitCast(offset));
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_add));
    } else {
        appendReservedI32Const(bytes, @truncate(@as(u64, @bitCast(offset))));
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_add));
    }
}

fn isAddressInData(tag: Wasm.ObjectRelocation.Tag) bool {
    return switch (tag) {
        .table_index_i32,
        .table_index_i64,
        .table_import_index_i32,
        .table_import_index_i64,
        .memory_addr_i32,
        .memory_addr_i64,
        .memory_addr_import_i32,
        .memory_addr_import_i64,
        => true,
        else => false,
    };
}

fn hasDataRelocs(f: *const Flush, wasm: *const Wasm) bool {
    if (wasm.uav_fixups.items.len > 0 or wasm.nav_fixups.items.len > 0 or wasm.func_table_fixups.items.len > 0) return true;
    for (f.data_segments.keys()) |segment_id| {
        const relocs = switch (segment_id.unpack(wasm)) {
            .object => |i| i.ptr(wasm).relocations(wasm),
            .__zig_error_name_table, .__zig_tag_name_table => return true,
            else => continue,
        };
        for (relocs.slice.tags(wasm), relocs.slice.offsets(wasm)) |tag, offset| {
            if (offset >= relocs.end) break;
            if (isAddressInData(tag)) return true;
        }
    }
    return false;
}

/// Whoever loads the module calls this once every global has its value.
fn emitApplyDataRelocsFunction(f: *const Flush, wasm: *const Wasm, bytes: *ArrayList(u8), is64: bool) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;

    try appendLeb128(gpa, bytes, @as(u32, 0)); // no locals
    try emitZcuDataRelocs(f, wasm, bytes, is64);
    for (f.data_segments.keys(), f.data_segments.values()) |segment_id, segment_addr| {
        const segment = switch (segment_id.unpack(wasm)) {
            .object => |i| i.ptr(wasm),
            else => continue,
        };
        const relocs = segment.relocations(wasm);
        for (
            relocs.slice.tags(wasm),
            relocs.slice.pointees(wasm),
            relocs.slice.offsets(wasm),
            relocs.slice.addends(wasm),
        ) |tag, pointee, offset, *addend| {
            if (offset >= relocs.end) break;
            if (!isAddressInData(tag)) continue;

            const address: Address = switch (tag) {
                .table_index_i32, .table_index_i64 => .{
                    .table = .fromObjectFunctionHandlingWeak(wasm, pointee.function),
                },
                .table_import_index_i32, .table_import_index_i64 => a: {
                    if (f.global_imports.contains(pointee.symbol_name)) {
                        break :a .{ .imported = .{ .name = pointee.symbol_name } };
                    }
                    break :a .{ .table = .fromSymbolName(wasm, pointee.symbol_name) };
                },
                .memory_addr_i32, .memory_addr_i64 => .{
                    .memory = RelocAddr.fromObjectData(wasm, pointee.data, addend.*).addr,
                },
                .memory_addr_import_i32, .memory_addr_import_i64 => a: {
                    if (f.global_imports.contains(pointee.symbol_name)) {
                        break :a .{ .imported = .{ .name = pointee.symbol_name, .addend = addend.* } };
                    }
                    break :a .{ .memory = RelocAddr.fromSymbolName(wasm, pointee.symbol_name, addend.*).addr };
                },
                else => unreachable,
            };
            const store64 = switch (tag) {
                .table_index_i64, .table_import_index_i64, .memory_addr_i64, .memory_addr_import_i64 => true,
                else => false,
            };

            try emitStoreAddress(wasm, bytes, segment_addr + (offset - segment.offset), address, is64, store64);
        }
    }
    try bytes.append(gpa, @backingInt(std.wasm.Opcode.end));
}

/// `place` is relative to `__memory_base`.
fn emitStoreAddress(
    wasm: *const Wasm,
    bytes: *ArrayList(u8),
    place: u32,
    address: Address,
    is64: bool,
    store64: bool,
) Allocator.Error!void {
    try bytes.ensureUnusedCapacity(wasm.base.comp.gpa, (1 + 5) + max_address_code_size + 1 + (1 + 1 + 5));
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.global_get));
    appendReservedUleb32(bytes, baseIndex(wasm, .__memory_base));
    emitAddress(wasm, bytes, address, is64);
    if (is64 and !store64) {
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_wrap_i64));
    } else if (!is64 and store64) {
        bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_extend_i32_u));
    }
    bytes.appendAssumeCapacity(@backingInt(@as(std.wasm.Opcode, if (store64) .i64_store else .i32_store)));
    // No alignment is promised: the data can be packed.
    bytes.appendAssumeCapacity(0);
    appendReservedUleb32(bytes, place);
}

/// The addresses in the data of Sig code.
fn emitZcuDataRelocs(f: *const Flush, wasm: *const Wasm, bytes: *ArrayList(u8), is64: bool) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;

    // Where the bytes of `Wasm.string_bytes` end up in memory.
    const Part = struct {
        off: u32,
        len: u32,
        addr: u32,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.off < b.off;
        }
        /// Data that was replaced or that nothing uses leaves its addresses behind.
        fn find(all: []const @This(), off: u32) ?u32 {
            var low: usize = 0;
            var high: usize = all.len;
            while (low < high) {
                const middle = low + (high - low) / 2;
                if (all[middle].off <= off) low = middle + 1 else high = middle;
            }
            if (low == 0) return null;
            const part = all[low - 1];
            return if (off - part.off < part.len) part.addr + (off - part.off) else null;
        }
    };
    var parts: ArrayList(Part) = .empty;
    defer parts.deinit(gpa);
    for (f.data_segments.keys(), f.data_segments.values()) |segment_id, addr| switch (segment_id.unpack(wasm)) {
        inline .uav_exe, .nav_exe => |i| {
            const code = i.value(wasm).code;
            const off = code.off.unwrap() orelse continue;
            try parts.append(gpa, .{ .off = off, .len = code.len, .addr = addr });
        },
        else => {},
    };
    mem.sortUnstable(Part, parts.items, {}, Part.lessThan);

    for (wasm.uav_fixups.items) |fixup| {
        const place = Part.find(parts.items, fixup.offset) orelse continue;
        const segment_id: Wasm.DataSegmentId = .pack(wasm, .{ .uav_exe = fixup.uavs_exe_index });
        const addr = f.data_segments.get(segment_id).? + fixup.addend;
        try emitStoreAddress(wasm, bytes, place, .{ .memory = addr }, is64, is64);
    }
    for (wasm.nav_fixups.items) |fixup| {
        const place = Part.find(parts.items, fixup.offset) orelse continue;
        try emitStoreAddress(wasm, bytes, place, .fromNav(wasm, fixup.nav_index, @bitCast(fixup.addend)), is64, is64);
    }
    for (wasm.func_table_fixups.items) |fixup| {
        const place = Part.find(parts.items, fixup.offset) orelse continue;
        try emitStoreAddress(wasm, bytes, place, .fromNav(wasm, fixup.nav_index, 0), is64, is64);
    }

    const entry_size: u32 = if (is64) 16 else 8;
    const NameTable = struct { table: Wasm.DataSegmentId, names: Wasm.DataSegmentId, offs: []const u32 };
    for ([_]NameTable{
        .{ .table = .__zig_error_name_table, .names = .__zig_error_names, .offs = wasm.error_name_offs.items },
        .{ .table = .__zig_tag_name_table, .names = .__zig_tag_names, .offs = wasm.tag_name_offs.items },
    }) |t| {
        const table = f.data_segments.get(t.table) orelse continue;
        const names = f.data_segments.get(t.names).?;
        for (t.offs, 0..) |off, k| {
            const place = table + @as(u32, @intCast(k)) * entry_size;
            try emitStoreAddress(wasm, bytes, place, .{ .memory = names + off }, is64, is64);
        }
    }
}

fn emitStartSection(gpa: Allocator, bytes: *ArrayList(u8), i: Wasm.OutputFunctionIndex) !void {
    const header_offset = try reserveVecSectionHeader(gpa, bytes);
    replaceVecSectionHeader(bytes, header_offset, .start, @backingInt(i));
}

fn emitTagIndexFunction(
    wasm: *Wasm,
    code: *ArrayList(u8),
    enum_type_ip: InternPool.Index,
) !void {
    const comp = wasm.base.comp;
    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;
    const enum_type = ip.loadEnumType(enum_type_ip);
    const tag_values = enum_type.field_values.get(ip);

    if (tag_values.len == 0) {
        // Auto-numbered

        const len = enum_type.field_names.len;
        // Of the parameter: the type of the numbers may be given even if they are not.
        const tag_bits = Zcu.Type.intInfo(.fromInterned(enum_type.int_tag_type), zcu).bits;
        const is_i64 = tag_bits > 32 and tag_bits <= 64;

        try code.ensureUnusedCapacity(gpa, 19 + 5 * 2);

        appendReservedUleb32(code, 0); // no locals

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block));
        code.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
        appendReservedUleb32(code, 0);

        appendAddressConst(code, len, is_i64);

        // if < len -> break out of block
        code.appendAssumeCapacity(@backingInt(@as(std.wasm.Opcode, if (is_i64) .i64_lt_u else .i32_lt_u)));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_if));
        appendReservedUleb32(code, 0);

        // invalid -> return -1
        appendReservedI32Const(code, ~@as(u32, 0));
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.@"return"));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));

        // valid -> return input
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
        appendReservedUleb32(code, 0);
        if (is_i64) code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_wrap_i64));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));

        return;
    }

    const int_info = Zcu.Type.intInfo(.fromInterned(enum_type.int_tag_type), zcu);
    const is_big_int = int_info.bits > 64;

    try code.ensureUnusedCapacity(
        gpa,
        (7 + tag_values.len * 6) * @sizeOf(std.wasm.Opcode) +
            (1 + tag_values.len * 1) * @sizeOf(std.wasm.BlockType) +
            (6 + tag_values.len * 3) * 5 + // appendReservedUleb32
            (tag_values.len * 2) * 11, // appendReservedI32Const / appendReservedI64Const
    );

    appendReservedUleb32(code, 0); // no locals

    for (tag_values, 0..) |tag_value, tag_index| {
        // block for this if case
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.block));
        code.appendAssumeCapacity(@backingInt(std.wasm.BlockType.empty));

        const val: Zcu.Value = .fromInterned(tag_value);
        if (is_big_int) {
            var val_space: Zcu.Value.BigIntSpace = undefined;
            const val_bigint = val.toBigInt(&val_space, zcu);
            const num_limbs = (int_info.bits + 63) / 64;

            const limbs = try gpa.alloc(u64, num_limbs);
            defer gpa.free(limbs);
            val_bigint.writeTwosComplement(@ptrCast(limbs), .little);

            try code.ensureUnusedCapacity(gpa, 35 * num_limbs);

            for (0..num_limbs) |limb_index| {
                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
                appendReservedUleb32(code, 0);

                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_load));
                appendReservedUleb32(code, @ctz(@as(u32, 8)));
                appendReservedUleb32(code, @intCast(limb_index * 8));

                appendReservedI64Const(code, limbs[limb_index]);
                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_ne));

                code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_if));
                appendReservedUleb32(code, 0);
            }
        } else {
            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.local_get));
            appendReservedUleb32(code, 0);

            switch (int_info.bits) {
                0...32 => {
                    const x: u32 = switch (int_info.signedness) {
                        .signed => @bitCast(@as(i32, @intCast(val.toSignedInt(zcu)))),
                        .unsigned => @intCast(val.toUnsignedInt(zcu)),
                    };
                    appendReservedI32Const(code, x);
                    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_ne));
                },
                33...64 => {
                    const x: u64 = switch (int_info.signedness) {
                        .signed => @bitCast(val.toSignedInt(zcu)),
                        .unsigned => val.toUnsignedInt(zcu),
                    };
                    appendReservedI64Const(code, x);
                    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_ne));
                },
                else => unreachable,
            }

            code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.br_if));
            appendReservedUleb32(code, 0);
        }

        appendReservedI32Const(code, @intCast(tag_index));

        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.@"return"));
        // end the block for this case
        code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
    }

    appendReservedI32Const(code, ~@as(u32, 0));

    code.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

/// Writes an unsigned 32-bit integer as a LEB128-encoded 'i32.const' value.
fn appendReservedI32Const(bytes: *ArrayList(u8), val: u32) void {
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i32_const));
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeSleb128(@as(i32, @bitCast(val))) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}

fn appendAddressConst(bytes: *ArrayList(u8), addr: u32, is64: bool) void {
    if (is64) appendReservedI64Const(bytes, addr) else appendReservedI32Const(bytes, addr);
}

/// Writes an unsigned 64-bit integer as a LEB128-encoded 'i64.const' value.
fn appendReservedI64Const(bytes: *ArrayList(u8), val: u64) void {
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.i64_const));
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeSleb128(@as(i64, @bitCast(val))) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}

fn appendReservedUleb32(bytes: *ArrayList(u8), val: u32) void {
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeUleb128(val) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}

fn appendGlobal(gpa: Allocator, bytes: *ArrayList(u8), mutable: u8, val: u64, is64: bool) Allocator.Error!void {
    try bytes.ensureUnusedCapacity(gpa, if (is64) 14 else 9);
    bytes.appendAssumeCapacity(@backingInt(@as(std.wasm.Valtype, if (is64) .i64 else .i32)));
    bytes.appendAssumeCapacity(mutable);
    if (is64) {
        appendReservedI64Const(bytes, val);
    } else {
        appendReservedI32Const(bytes, @intCast(val));
    }
    bytes.appendAssumeCapacity(@backingInt(std.wasm.Opcode.end));
}

fn appendLeb128(gpa: Allocator, bytes: *ArrayList(u8), value: anytype) Allocator.Error!void {
    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, bytes);
    defer bytes.* = aw.toArrayList();
    return aw.writer.writeLeb128(value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

fn appendReservedLeb128(bytes: *ArrayList(u8), value: anytype) void {
    var w: std.Io.Writer = .fromArrayList(bytes);
    defer bytes.* = w.toArrayList();
    return w.writeLeb128(value) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
}
