//! Symbol names and versions: `--wrap`, `foo@VERSION` names made by `.symver`, version scripts,
//! `.gnu.version_d`.

/// Rewrites symbol names before symbols are resolved.
pub fn prepareNames(elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;
    const wrap = elf_file.opts.wrap;

    if (wrap.len > 0) if (elf_file.zigObjectPtr()) |zo| {
        for (zo.global_symbols.items) |index| {
            const sym = &zo.symbols.items[index];
            if (zo.symtab.items(.elf_sym)[sym.esym_index].shndx != elf.SHN_UNDEF) continue;
            const new_name = (try wrappedName(gpa, wrap, zo.getString(sym.name_offset))) orelse continue;
            defer gpa.free(new_name);
            sym.name_offset = try zo.addString(gpa, new_name);
        }
    };

    for (elf_file.objects.items) |file_index| {
        const object = elf_file.file(file_index).?.object;
        const first_global = object.first_global orelse continue;
        for (object.globals(), first_global..) |*sym, i| {
            const is_undefined = object.symtab.items[i].shndx == elf.SHN_UNDEF;
            const name = object.getString(sym.name_offset);
            if (is_undefined and wrap.len > 0) {
                if (try wrappedName(gpa, wrap, name)) |new_name| {
                    defer gpa.free(new_name);
                    sym.name_offset = try object.addString(gpa, new_name);
                    continue;
                }
            }
            const versioned = VersionedName.parse(name) orelse continue;
            // A definition `foo@VERSION` that is not the default keeps its full name, so that it does
            // not satisfy plain references to `foo`.
            const use_base = if (is_undefined)
                isDefaultInSharedObject(elf_file, versioned)
            else
                versioned.is_default;
            if (use_base) {
                const base = try gpa.dupe(u8, versioned.base);
                defer gpa.free(base);
                sym.name_offset = try object.addString(gpa, base);
            }
        }
    }
}

/// `foo` becomes `__wrap_foo` and `__real_foo` becomes `foo`.
fn wrappedName(gpa: Allocator, wrap: []const []const u8, name: []const u8) Allocator.Error!?[]u8 {
    const real_prefix = "__real_";
    for (wrap) |symbol| {
        if (mem.eql(u8, name, symbol)) return try gpa.print("__wrap_{s}", .{name});
        if (mem.startsWith(u8, name, real_prefix) and mem.eql(u8, name[real_prefix.len..], symbol))
            return try gpa.dupe(u8, symbol);
    }
    return null;
}

pub const VersionedName = struct {
    base: []const u8,
    version: []const u8,
    /// `foo@@VERSION`
    is_default: bool,

    pub fn parse(name: []const u8) ?VersionedName {
        const at = mem.findScalar(u8, name, '@') orelse return null;
        if (at == 0) return null;
        const is_default = mem.startsWith(u8, name[at..], "@@");
        const version = name[at + @as(usize, if (is_default) 2 else 1) ..];
        if (version.len == 0) return null;
        return .{ .base = name[0..at], .version = version, .is_default = is_default };
    }
};

/// Shared objects list their default versions under the plain name.
fn isDefaultInSharedObject(elf_file: *Elf, versioned: VersionedName) bool {
    for (elf_file.shared_objects.values()) |index| {
        const so = elf_file.file(index).?.shared_object;
        for (so.parsed.symtab, so.parsed.symbols, so.parsed.versyms) |esym, sym, versym| {
            if (esym.shndx == elf.SHN_UNDEF or sym.mangled_name != esym.name) continue;
            if (versym.VERSION <= elf.Versym.GLOBAL.VERSION) continue;
            if (!mem.eql(u8, so.getString(esym.name), versioned.base)) continue;
            if (mem.eql(u8, so.versionString(versym), versioned.version)) return true;
        }
    }
    return false;
}

/// Reads `--version-script`.
pub fn loadScript(elf_file: *Elf) !void {
    const path = elf_file.opts.version_script orelse return;
    if (elf_file.version_script != null) return;
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const source = path.root_dir.handle.readFileAlloc(comp.io, path.sub_path, gpa, .limited(64 * 1024 * 1024)) catch |err|
        return diags.failParse(path, "cannot read the version script: {t}", .{err});
    elf_file.version_script_source = source;
    var failure: VersionScript.Failure = .{};
    elf_file.version_script = VersionScript.parse(gpa, source, &failure) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidVersionScript => return diags.failParse(path, "version script line {d}: {s}", .{
            failure.line, failure.message,
        }),
    };
}

/// Gives every defined global symbol its version, or makes it local. Runs after symbols are resolved
/// and before exports are chosen.
pub fn assign(elf_file: *Elf) !void {
    // Executables export nothing unless asked to (`-rdynamic`), and then there is nothing to choose.
    const applies = elf_file.default_sym_version != elf.Versym.LOCAL;

    if (elf_file.zigObjectPtr()) |zo| {
        for (zo.global_symbols.items) |index| {
            const sym = &zo.symbols.items[index];
            const esym = zo.symtab.items(.elf_sym)[sym.esym_index];
            if (applies and esym.shndx != elf.SHN_UNDEF)
                try assignSymbol(elf_file, zo.index, sym, zo.getString(sym.name_offset));
        }
    }
    for (elf_file.objects.items) |file_index| {
        const object = elf_file.file(file_index).?.object;
        const first_global = object.first_global orelse continue;
        for (object.globals(), first_global..) |*sym, i| {
            const esym = object.symtab.items[i];
            const ref = object.resolveSymbol(@intCast(i), elf_file);
            if (applies and esym.shndx != elf.SHN_UNDEF and ref.file == object.index)
                // The original name still has the version that `.symver` gave it.
                try assignSymbol(elf_file, object.index, sym, object.getString(esym.name));
        }
    }
    // The most restrictive visibility of all mentions of a symbol counts, so this comes last.
    if (elf_file.zigObjectPtr()) |zo| {
        for (zo.global_symbols.items, 0..) |index, i| {
            const esym = zo.symtab.items(.elf_sym)[zo.symbols.items[index].esym_index];
            hideReferenced(elf_file, zo.resolveSymbol(@intCast(i | ZigObject.global_symbol_bit), elf_file), esym);
        }
    }
    for (elf_file.objects.items) |file_index| {
        const object = elf_file.file(file_index).?.object;
        const first_global = object.first_global orelse continue;
        for (object.symtab.items[first_global..], first_global..) |esym, i| {
            hideReferenced(elf_file, object.resolveSymbol(@intCast(i), elf_file), esym);
        }
    }

    if (elf_file.version_script) |*script| {
        if (!applies or elf_file.opts.allow_undefined_version) return;
        const diags = &elf_file.base.comp.link_diags;
        var failed = false;
        for (script.exact.keys(), script.exact.values()) |name, entry| {
            if (entry.used) continue;
            failed = true;
            diags.addError("version script names symbol '{s}', which is not defined", .{name});
        }
        if (failed) return error.AlreadyReported;
    }
}

fn hideReferenced(elf_file: *Elf, ref: Elf.Ref, esym: elf.Elf64.Sym) void {
    switch (esym.other.visibility) {
        .HIDDEN, .INTERNAL => {},
        else => return,
    }
    const sym = elf_file.symbol(ref) orelse return;
    if (sym.file(elf_file).? == .shared_object) return;
    sym.version_index = .LOCAL;
}

fn assignSymbol(elf_file: *Elf, file_index: File.Index, sym: *Symbol, original_name: []const u8) !void {
    if (VersionedName.parse(original_name)) |versioned| {
        const index = (if (elf_file.version_script) |*s| s.versionIndex(versioned.version) else null) orelse index: {
            if (!elf_file.base.isDynLib()) return;
            if (elf_file.opts.version_script != null)
                return elf_file.failFile(file_index, "symbol {s} has version {s}, which the version script does not define", .{
                    original_name, versioned.version,
                });
            // Without a script the names say which versions there are.
            if (elf_file.version_script == null) elf_file.version_script = .{};
            const versions = &elf_file.version_script.?.versions;
            try versions.append(elf_file.base.comp.gpa, .{ .name = versioned.version });
            break :index @as(u15, @intCast(versions.items.len - 1 + VersionScript.first_version_index));
        };
        sym.version_index = .{ .VERSION = index, .HIDDEN = !versioned.is_default };
        // Mentions in the script count as used.
        _ = elf_file.version_script.?.find(versioned.base);
        return;
    }
    const index = (if (elf_file.version_script) |*s| s else return).find(original_name) orelse return;
    sym.version_index = .{ .VERSION = index, .HIDDEN = false };
}

/// `.gnu.version_d`
pub const VerdefSection = struct {
    /// The base definition is the file itself.
    base_name: u32 = 0,
    base_hash: u32 = 0,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { name: u32, hash: u32 };
    const entry_size = @sizeOf(elf.Verdef) + @sizeOf(elf.Verdaux);

    pub fn deinit(vd: *VerdefSection, gpa: Allocator) void {
        vd.entries.deinit(gpa);
    }

    pub fn generate(vd: *VerdefSection, elf_file: *Elf) !void {
        const gpa = elf_file.base.comp.gpa;
        const script = &elf_file.version_script.?;
        const file_name = elf_file.soname orelse fs.path.basename(elf_file.base.emit.sub_path);
        vd.base_name = try elf_file.insertDynString(file_name);
        vd.base_hash = HashSection.hasher(elf_file.getDynString(vd.base_name));
        try vd.entries.ensureTotalCapacityPrecise(gpa, script.versions.items.len);
        vd.entries.clearRetainingCapacity();
        for (script.versions.items) |version| {
            const name = try elf_file.insertDynString(version.name);
            vd.entries.appendAssumeCapacity(.{
                .name = name,
                .hash = HashSection.hasher(elf_file.getDynString(name)),
            });
        }
    }

    /// Including the base definition.
    pub fn count(vd: VerdefSection) u32 {
        return @intCast(vd.entries.items.len + 1);
    }

    pub fn size(vd: VerdefSection) usize {
        return vd.count() * entry_size;
    }

    pub fn write(vd: VerdefSection, writer: *std.Io.Writer) !void {
        try writeEntry(writer, .{ .name = vd.base_name, .hash = vd.base_hash }, 1, elf.VER_FLG_BASE, vd.entries.items.len == 0);
        for (vd.entries.items, VersionScript.first_version_index..) |entry, index| {
            try writeEntry(writer, entry, @intCast(index), 0, index == vd.entries.items.len + 1);
        }
    }

    fn writeEntry(writer: *std.Io.Writer, entry: Entry, index: u16, flags: u16, is_last: bool) !void {
        try writer.writeStruct(@as(elf.Verdef, .{
            .version = 1,
            .flags = flags,
            .ndx = @fromBackingInt(index),
            .cnt = 1,
            .hash = entry.hash,
            .aux = @sizeOf(elf.Verdef),
            .next = if (is_last) 0 else entry_size,
        }), .little);
        try writer.writeStruct(@as(elf.Verdaux, .{ .name = entry.name, .next = 0 }), .little);
    }

    test write {
        const gpa = std.testing.allocator;
        var vd: VerdefSection = .{ .base_name = 1, .base_hash = 2 };
        defer vd.deinit(gpa);
        try vd.entries.append(gpa, .{ .name = 3, .hash = 4 });
        var buffer: [2 * entry_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try vd.write(&writer);
        try std.testing.expectEqual(vd.size(), writer.end);
        // The first entry links to the second, which is the last.
        try std.testing.expectEqual(@as(u32, entry_size), mem.readInt(u32, buffer[16..20], .little));
        try std.testing.expectEqual(@as(u16, 2), mem.readInt(u16, buffer[entry_size + 4 ..][0..2], .little));
        try std.testing.expectEqual(@as(u32, 0), mem.readInt(u32, buffer[entry_size + 16 ..][0..4], .little));
    }
};

test "VersionedName.parse" {
    const default = VersionedName.parse("foo@@V1").?;
    try std.testing.expectEqualStrings("foo", default.base);
    try std.testing.expectEqualStrings("V1", default.version);
    try std.testing.expect(default.is_default);
    const old = VersionedName.parse("foo@V0").?;
    try std.testing.expectEqualStrings("V0", old.version);
    try std.testing.expect(!old.is_default);
    try std.testing.expect(VersionedName.parse("foo") == null);
    try std.testing.expect(VersionedName.parse("foo@") == null);
}

test wrappedName {
    const gpa = std.testing.allocator;
    const wrap: []const []const u8 = &.{"malloc"};
    const wrapped = (try wrappedName(gpa, wrap, "malloc")).?;
    defer gpa.free(wrapped);
    try std.testing.expectEqualStrings("__wrap_malloc", wrapped);
    const real = (try wrappedName(gpa, wrap, "__real_malloc")).?;
    defer gpa.free(real);
    try std.testing.expectEqualStrings("malloc", real);
    try std.testing.expect(try wrappedName(gpa, wrap, "free") == null);
}

const std = @import("std");
const elf = std.elf;
const fs = std.fs;
const mem = std.mem;
const Allocator = mem.Allocator;

const Elf = @import("../Elf.sig");
const File = @import("file.sig").File;
const HashSection = @import("synthetic_sections.sig").HashSection;
const Symbol = @import("Symbol.sig");
const VersionScript = @import("VersionScript.sig");
const ZigObject = @import("ZigObject.sig");
