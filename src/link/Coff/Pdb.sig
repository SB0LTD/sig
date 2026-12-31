//! The PDB of an image that `Linker.sig` has made: the debug information of all its objects, ours
//! among them, with the addresses the linker gave to their sections.

const std = @import("std");
const Allocator = std.mem.Allocator;

const link = @import("../../link.sig");
const CodeView = @import("../CodeView.sig");
const Linker = @import("Linker.sig");
const pdb = @import("sig_pdb");
const cv = pdb.cv;
const none = Linker.none;

/// How the image names its PDB. Null: it gets none.
pub fn imagePath(base: *const link.File, options: *const link.File.OpenOptions, arena: Allocator) Allocator.Error!?[]const u8 {
    if (!CodeView.have_pdb or base.comp.config.debug_format != .code_view) return null;
    _, const path = try CodeView.pdbPath(base, options, arena);
    return std.fs.path.basename(path);
}

/// `linker` has made the image.
pub fn write(base: *const link.File, options: *const link.File.OpenOptions, linker: *const Linker) link.Error!void {
    if (!CodeView.have_pdb) unreachable;
    const comp = base.comp;
    var arena_state: std.heap.ArenaAllocator = .init(comp.gpa);
    defer arena_state.deinit();
    const dir, const path = try CodeView.pdbPath(base, options, arena_state.allocator());
    writeTo(comp.gpa, comp.io, dir, path, linker) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.AlreadyReported => |e| return e,
        else => |e| return comp.link_diags.fail("failed to write debug information to '{s}': {t}", .{ path, e }),
    };
}

/// Only if `CodeView.have_pdb`.
pub fn writeTo(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, linker: *const Linker) !void {
    if (!CodeView.have_pdb) unreachable;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var types = try CodeView.Types.newTable(gpa, 1 << 20, 1 << 14);
    defer CodeView.Types.freeTable(gpa, types);
    var ids = try CodeView.Types.newTable(gpa, 1 << 18, 1 << 12);
    defer CodeView.Types.freeTable(gpa, ids);
    var out: Output = .{
        .gpa = gpa,
        .arena = arena,
        .linker = linker,
        .types = &types,
        .ids = &ids,
        .names = try CodeView.newNames(arena),
        .scratch = try arena.alloc(u8, pdb.merge.scratch_size),
    };
    defer out.globals.deinit(gpa);

    const module_of = try arena.alloc(u16, linker.objects.items.len);
    for (linker.objects.items, module_of) |*object, *module| {
        if (!isUsed(linker, object)) continue;
        module.* = try out.nextModule();
        try out.addObject(object, module.*);
    }
    try out.addContributions(module_of);
    const globals_end = out.globals.items.len;
    try out.addPublics();

    try CodeView.createFile(io, dir, path, arena, globals_end, .{
        .cpu = switch (linker.options.machine) {
            .x86 => .x86,
            .x86_64 => .x64,
            .aarch64 => .arm64,
        },
        .guid = linker.debug_guid,
        .signature = linker.timestamp,
        .types = &types,
        .ids = &ids,
        .names = &out.names,
        .modules = out.modules.items,
        .contributions = out.contributions.items,
        .section_headers = sectionHeaders(linker.image),
        .symbols = out.globals.items,
        .globals = undefined,
        .publics = undefined,
    });
}

/// Those of the finished image, `.reloc` included.
fn sectionHeaders(image: []const u8) []const [40]u8 {
    const pe: usize = cv.get(u32, image, 0x3c);
    const count: usize = cv.get(u16, image, pe + 6);
    const start = pe + 24 + cv.get(u16, image, pe + 20);
    return @ptrCast(image[start..][0 .. 40 * count]);
}

/// Whether something of the object is in the image, or its debug information speaks of the image.
fn isUsed(linker: *const Linker, object: *const Linker.Object) bool {
    for (linker.sections.items[object.first_section..][0..object.section_count]) |*section| {
        if (section.live and (section.state == .codeview or isPlaced(section))) return true;
    }
    return false;
}
fn isPlaced(section: *const Linker.Section) bool {
    return section.live and section.state == .active and section.output != none and section.size > 0;
}

/// Section 0: not in the image.
const Place = struct { section: u16 = 0, offset: u32 = 0 };

/// Where a symbol is. That of a function that was folded into an equal one is there.
fn placeOf(linker: *const Linker, index: u32) Place {
    const symbol = &linker.symbols.items[linker.followed(index)];
    if (symbol.kind != .defined or symbol.section == none) return .{};
    const section = &linker.sections.items[linker.kept(symbol.section)];
    if (!section.live or section.state != .active or section.output == none) return .{};
    if (section.output >= linker.outputs.items.len) return .{};
    const rva = section.rva +% @as(u32, @truncate(symbol.value));
    return .{ .section = @intCast(section.output + 1), .offset = rva -% linker.outputs.items[section.output].rva };
}

/// Applies the relocations of a section with debug information to `data`, a copy of it.
fn relocate(linker: *const Linker, object: *const Linker.Object, section: *const Linker.Section, data: []u8) error{Invalid}!void {
    const Kinds = struct { section: u16, offset: u16 };
    const kinds: Kinds = switch (linker.options.machine) {
        .x86, .x86_64 => .{ .section = 0xa, .offset = 0xb },
        .aarch64 => .{ .section = 0xd, .offset = 0x8 },
    };
    var i: usize = 0;
    while (i + 10 <= section.relocs.len) : (i += 10) {
        const kind = cv.get(u16, section.relocs, i + 8);
        if (kind != kinds.section and kind != kinds.offset) continue;
        const at = cv.get(u32, section.relocs, i) -% section.address;
        const width: u32 = if (kind == kinds.section) 2 else 4;
        const number = cv.get(u32, section.relocs, i + 4);
        if (at > data.len or data.len - at < width or number >= object.symbols.len) return error.Invalid;
        const place = placeOf(linker, object.symbols[number]);
        if (kind == kinds.section)
            cv.put(u16, data, at, if (place.section == 0) 0 else cv.get(u16, data, at) +% place.section)
        else
            cv.put(u32, data, at, cv.get(u32, data, at) +% place.offset);
    }
}

const Output = struct {
    gpa: Allocator,
    arena: Allocator,
    linker: *const Linker,
    types: *pdb.Table,
    ids: *pdb.Table,
    names: pdb.Names,
    scratch: []u8,
    /// First the globals, then the publics.
    globals: std.ArrayList(u8) = .empty,
    modules: std.ArrayList(pdb.Module) = .empty,
    contributions: std.ArrayList(pdb.Contribution) = .empty,
    /// Archives whose members have their types in a PDB of their own, as those of Microsoft do.
    without_types: std.hash_map.String(void) = .empty,

    fn nextModule(out: *Output) error{TooLarge}!u16 {
        return std.math.cast(u16, out.modules.items.len) orelse error.TooLarge;
    }

    /// Without debug information the module says at least whose code it is.
    fn addObject(out: *Output, object: *const Linker.Object, number: u16) CodeView.WriteError!void {
        const in_archive = object.member.len > 0;
        var module: pdb.Module = .{
            .name = if (in_archive) object.member else object.path,
            .object = object.path,
        };
        out.merge(object, number, &module) catch |err| switch (err) {
            error.Invalid, error.Unsupported => |e| {
                // Once is enough: the C runtime has hundreds of them.
                const seen = in_archive and e == error.Unsupported and
                    (try out.without_types.getOrPut(out.arena, object.path)).found_existing;
                if (!seen) CodeView.warnLeftOut(try out.arena.print("{f}", .{object.*}), e);
            },
            else => |e| return e,
        };
        try out.modules.append(out.arena, module);
    }

    fn merge(out: *Output, object: *const Linker.Object, number: u16, module: *pdb.Module) CodeView.MergeError!void {
        const linker = out.linker;
        const sections = linker.sections.items[object.first_section..][0..object.section_count];
        var temporary: std.heap.ArenaAllocator = .init(out.gpa);
        defer temporary.deinit();
        const temp = temporary.allocator();

        var map: []const u32 = &.{};
        var has_types = false;
        var size: usize = 0;
        for (sections) |*section| {
            if (!section.live or section.state != .codeview) continue;
            if (std.mem.eql(u8, section.name, ".debug$S")) {
                size += section.data.len;
            } else if (std.mem.eql(u8, section.name, ".debug$T")) {
                if (section.data.len == 0) continue;
                // A file has one such section; a second one's indices would mean other types.
                if (has_types) return error.Unsupported;
                has_types = true;
                map = try CodeView.mergeTypes(out.gpa, temp, out.types, out.ids, section.data, out.scratch);
            } else if (std.mem.eql(u8, section.name, ".debug$P")) {
                // A precompiled header.
                return error.Unsupported;
            }
        }
        if (size == 0) return;

        try out.globals.ensureUnusedCapacity(out.gpa, 2 * size + 64);
        var globals: cv.Out = .init(out.globals.unusedCapacitySlice());
        var merged: pdb.merge.Object = .{
            .ids = out.ids,
            .names = &out.names,
            .map = map,
            .module = number,
            .symbols = .init(try temp.alloc(u8, 2 * size + 64)),
            .globals = &globals,
            .lines = .init(try temp.alloc(u8, 2 * size + 64)),
            .files = try temp.alloc(u32, size / 8 + 1),
        };
        // Any of the sections may have the names that the others need.
        const parts = try temp.alloc([]u8, sections.len);
        for (sections, parts) |*section, *part| {
            part.* = &.{};
            if (!section.live or section.state != .codeview or section.data.len == 0) continue;
            if (!std.mem.eql(u8, section.name, ".debug$S")) continue;
            part.* = try temp.dupe(u8, section.data);
            try relocate(linker, object, section, part.*);
            merged.scan(part.*) catch |err| return CodeView.mergeError(err);
        }
        try CodeView.enlargeNames(out.arena, &out.names, size / 8 + 1, merged.strings.len + 1);
        for (parts) |part| {
            if (part.len > 0) merged.add(part) catch |err| return CodeView.mergeError(err);
        }
        cv.linkScopes(merged.symbols.written(), pdb.module_symbols_at, try temp.alloc(u32, 1 << 12)) catch |err|
            return CodeView.mergeError(err);

        module.symbols = try out.arena.dupe(u8, merged.symbols.written());
        module.lines = try out.arena.dupe(u8, merged.lines.written());
        module.files = try out.arena.dupe(u32, merged.files[0..merged.num_files]);
        out.globals.items.len += globals.n;
    }

    /// Every section that is in the image. One that was left out or folded into another has none:
    /// its bytes are the other's.
    fn addContributions(out: *Output, module_of: []const u16) CodeView.WriteError!void {
        const linker = out.linker;
        // What the linker made itself.
        var own: ?u16 = null;
        for (linker.sections.items) |*section| {
            if (!isPlaced(section) or section.output >= linker.outputs.items.len) continue;
            const module = if (section.object != none) module_of[section.object] else own orelse made: {
                const next = try out.nextModule();
                try out.modules.append(out.arena, .{ .name = "* Linker *", .object = "" });
                own = next;
                break :made next;
            };
            const output = &linker.outputs.items[section.output];
            try out.contributions.append(out.arena, .{
                .section = @intCast(section.output + 1),
                .offset = section.rva - output.rva,
                .size = section.size,
                .characteristics = section.flags,
                .module = module,
            });
        }
        std.mem.sortUnstable(pdb.Contribution, out.contributions.items, {}, pdb.Contribution.before);
    }

    /// Every external symbol of the image, also those of objects without debug information.
    fn addPublics(out: *Output) CodeView.WriteError!void {
        const linker = out.linker;
        const executable = 0x2000_0000;
        for (linker.symbols.items, 0..) |*symbol, i| {
            if (!symbol.is_global or symbol.kind != .defined or symbol.name.len == 0) continue;
            const place = placeOf(linker, @intCast(i));
            if (place.section == 0) continue;
            const is_code = linker.outputs.items[place.section - 1].flags & executable != 0;
            try out.globals.ensureUnusedCapacity(out.gpa, pdb.merge.scratch_size);
            var o: cv.Out = .init(out.globals.unusedCapacitySlice());
            cv.pub32(&o, is_code, place.offset, place.section, symbol.name) catch |err| return CodeView.narrow(err);
            out.globals.items.len += o.n;
        }
    }
};

test "symbols of folded and of missing code" {
    if (!CodeView.have_pdb) return error.SkipZigTest;
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var linker: Linker = try .init(arena, .{ .machine = .x86_64, .name = "a.exe" });
    try linker.outputs.append(arena, .{ .name = ".text", .flags = 0, .rva = 0x1000 });
    const template: Linker.Section = .{ .object = 0, .name = ".text$x", .size = 16, .flags = 0 };
    var section = template;
    section.live = true;
    section.output = 0;
    section.rva = 0x1040;
    try linker.sections.append(arena, section); // 0: in the image
    section = template;
    section.replacement = 0;
    try linker.sections.append(arena, section); // 1: the same as 0
    try linker.sections.append(arena, template); // 2: nothing refers to it
    for (0..3) |i| try linker.symbols.append(arena, .{
        .name = "f",
        .kind = .defined,
        .section = @intCast(i),
        .value = 4,
    });
    try linker.symbols.append(arena, .{ .name = "weak", .fallback = 1 });
    const there: Place = .{ .section = 1, .offset = 0x44 };
    try testing.expectEqualDeep(there, placeOf(&linker, 0));
    try testing.expectEqualDeep(there, placeOf(&linker, 1));
    try testing.expectEqualDeep(Place{}, placeOf(&linker, 2));
    try testing.expectEqualDeep(there, placeOf(&linker, 3));

    // SECREL and SECTION of the symbols 1 and 2.
    var data: [12]u8 = @splat(0);
    data[0] = 2;
    section.relocs = &.{
        0, 0, 0, 0, 1, 0, 0, 0, 0xb, 0,
        4, 0, 0, 0, 1, 0, 0, 0, 0xa, 0,
        6, 0, 0, 0, 2, 0, 0, 0, 0xb, 0,
        10, 0, 0, 0, 2, 0, 0, 0, 0xa, 0,
    };
    var numbers = [_]u32{ 0, 1, 2 };
    const object: Linker.Object = .{
        .path = "a.obj",
        .member = "",
        .first_section = 0,
        .section_count = 3,
        .symbols = &numbers,
    };
    try relocate(&linker, &object, &section, &data);
    try testing.expectEqualSlices(u8, &.{ 0x46, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 }, &data);
    try testing.expectError(error.Invalid, relocate(&linker, &object, &section, data[0..8]));

    try testing.expect(isPlaced(&linker.sections.items[0]));
    try testing.expect(!isPlaced(&linker.sections.items[1]));
}
