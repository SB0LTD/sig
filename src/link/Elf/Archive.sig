const Archive = @This();

const std = @import("std");
const Io = std.Io;
const assert = std.safety.assert;
const elf = std.elf;
const fs = std.fs;
const log = std.log.scoped(.link);
const math = std.math;
const mem = std.mem;
const Path = std.Build.Cache.Path;
const Allocator = std.mem.Allocator;

const Diags = @import("../../link.sig").Diags;
const Elf = @import("../Elf.sig");
const File = @import("file.sig").File;
const Object = @import("Object.sig");
const StringTable = @import("../StringTable.sig");

objects: []const Object,
/// '\n'-delimited
strtab: []const u8,

pub fn deinit(a: *Archive, gpa: Allocator) void {
    gpa.free(a.objects);
    gpa.free(a.strtab);
    a.* = undefined;
}

pub fn parse(
    gpa: Allocator,
    io: Io,
    diags: *Diags,
    file_handles: *std.ArrayList(File.Handle),
    path: Path,
    handle_index: File.HandleIndex,
) !Archive {
    const file = file_handles.items[handle_index];
    var pos: usize = 0;
    // A thin archive only names its members; they are separate files.
    const is_thin: bool = is_thin: {
        var magic_buffer: [elf.ARMAG.len]u8 = undefined;
        const n = try file.readPositionalAll(io, &magic_buffer, pos);
        if (n != magic_buffer.len) return error.BadMagic;
        pos += magic_buffer.len;
        if (mem.eql(u8, &magic_buffer, elf.ARMAG)) break :is_thin false;
        if (mem.eql(u8, &magic_buffer, thin_magic)) break :is_thin true;
        return error.BadMagic;
    };

    const size = (try file.stat(io)).size;

    var objects: std.ArrayList(Object) = .empty;
    defer objects.deinit(gpa);

    var strtab: std.ArrayList(u8) = .empty;
    defer strtab.deinit(gpa);

    while (pos < size) {
        var hdr: elf.ar_hdr = undefined;
        {
            const n = try file.readPositionalAll(io, mem.asBytes(&hdr), pos);
            if (n != @sizeOf(elf.ar_hdr)) return error.UnexpectedEndOfFile;
        }
        pos += @sizeOf(elf.ar_hdr);

        if (!mem.eql(u8, &hdr.ar_fmag, elf.ARFMAG)) {
            return diags.failParse(path, "invalid archive header delimiter: {f}", .{
                std.ascii.hexEscape(&hdr.ar_fmag, .lower),
            });
        }

        const obj_size = try hdr.size();
        const is_table = hdr.isSymtab() or hdr.isSymtab64() or hdr.isStrtab();
        // The size field of a member of a thin archive is the size of the other file.
        const stored_size: usize = if (is_thin and !is_table) 0 else obj_size;
        defer pos = std.mem.alignForward(usize, pos + stored_size, 2);

        if (hdr.isSymtab() or hdr.isSymtab64()) continue;
        if (hdr.isStrtab()) {
            try strtab.resize(gpa, obj_size);
            const amt = try file.readPositionalAll(io, strtab.items, pos);
            if (amt != obj_size) return error.InputOutput;
            continue;
        }
        if (hdr.isSymdef() or hdr.isSymdefSorted()) continue;

        // BSD archives keep a long name in front of the contents: "#1/<length>".
        var bsd_name: []u8 = &.{};
        defer gpa.free(bsd_name);
        if (try bsdNameLength(&hdr)) |len| {
            if (is_thin or len > obj_size) return diags.failParse(path, "corrupt archive member name", .{});
            bsd_name = try gpa.alloc(u8, len);
            if (try file.readPositionalAll(io, bsd_name, pos) != len) return error.UnexpectedEndOfFile;
        }

        const name: []const u8 = if (bsd_name.len > 0)
            mem.sliceTo(bsd_name, 0)
        else if (hdr.name()) |name|
            name
        else if (try hdr.nameOffset()) |off|
            memberName(strtab.items, off) orelse
                return diags.failParse(path, "archive member name is outside the name table", .{})
        else
            return diags.failParse(path, "cannot read the name of an archive member", .{});

        // The symbol tables of BSD archives.
        if (mem.eql(u8, name, "__.SYMDEF") or mem.eql(u8, name, "__.SYMDEF SORTED") or
            mem.eql(u8, name, "__.SYMDEF_64")) continue;

        if (is_thin) {
            const member_path = try thinMemberPath(gpa, path, mem.trimEnd(u8, name, "/"));
            errdefer gpa.free(member_path);
            const member_file = path.root_dir.handle.openFile(io, member_path, .{}) catch |err|
                return diags.failParse(path, "cannot open member '{s}' of the thin archive: {t}", .{ member_path, err });
            const member_handle = Elf.addFileHandle(gpa, file_handles, member_file) catch |err| {
                member_file.close(io);
                return err;
            };
            try objects.append(gpa, .{
                .archive = null,
                .path = .{ .root_dir = path.root_dir, .sub_path = member_path },
                .file_handle = member_handle,
                .index = undefined,
                .alive = false,
            });
            continue;
        }

        const object: Object = .{
            .archive = .{
                .path = .{
                    .root_dir = path.root_dir,
                    .sub_path = try gpa.dupe(u8, path.sub_path),
                },
                .offset = pos + bsd_name.len,
                .size = @intCast(obj_size - bsd_name.len),
            },
            .path = Path.initCwd(try gpa.dupe(u8, name)),
            .file_handle = handle_index,
            .index = undefined,
            .alive = false,
        };

        log.debug("extracting object '{f}' from archive '{f}'", .{
            @as(Path, object.path), @as(Path, path),
        });

        try objects.append(gpa, object);
    }

    try objects.shrinkToLen(gpa);
    try strtab.shrinkToLen(gpa);

    return .{
        .objects = objects.toOwnedSliceAssert(),
        .strtab = strtab.toOwnedSliceAssert(),
    };
}

pub fn stringTableLookup(strtab: []const u8, off: u32) [:'\n']const u8 {
    const slice = strtab[off..];
    return slice[0..mem.findScalar(u8, slice, '\n').? :'\n'];
}

const thin_magic = elf.ARMAG_THIN;

/// Members of a thin archive are named relative to the directory of the archive.
fn thinMemberPath(gpa: Allocator, archive_path: Path, name: []const u8) Allocator.Error![]u8 {
    if (fs.path.isAbsolute(name)) return gpa.dupe(u8, name);
    const dir = fs.path.dirname(archive_path.sub_path) orelse return gpa.dupe(u8, name);
    return fs.path.join(gpa, &.{ dir, name });
}

fn bsdNameLength(hdr: *const elf.ar_hdr) !?usize {
    const prefix = "#1/";
    if (!mem.startsWith(u8, &hdr.ar_name, prefix)) return null;
    const digits = mem.trimEnd(u8, hdr.ar_name[prefix.len..], " ");
    return try std.fmt.parseInt(usize, digits, 10);
}

/// Like `stringTableLookup`, for offsets that come from a file.
fn memberName(strtab: []const u8, off: u32) ?[]const u8 {
    if (off >= strtab.len) return null;
    return mem.sliceTo(strtab[off..], '\n');
}

test thinMemberPath {
    const gpa = std.testing.allocator;
    const root = Path.initCwd("out/libfoo.a");
    const joined = try thinMemberPath(gpa, root, "a.o");
    defer gpa.free(joined);
    const expected = try fs.path.join(gpa, &.{ "out", "a.o" });
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, joined);
}

test bsdNameLength {
    var hdr = setArHdr(.{ .name = .{ .name = "#1/20" }, .size = 0 });
    @memcpy(hdr.ar_name[0..6], "#1/20 ");
    try std.testing.expectEqual(@as(?usize, 20), try bsdNameLength(&hdr));
    @memcpy(hdr.ar_name[0..6], "foo.o/");
    try std.testing.expectEqual(@as(?usize, null), try bsdNameLength(&hdr));
}

test memberName {
    try std.testing.expectEqualStrings("b.o/", memberName("a.o/\nb.o/\n", 5).?);
    try std.testing.expect(memberName("a.o/\n", 6) == null);
}

pub fn setArHdr(opts: struct {
    name: union(enum) {
        /// Whether the offsets in it have 32 or 64 bits.
        symtab: Elf.PtrWidth,
        strtab: void,
        name: []const u8,
        name_off: u32,
    },
    size: usize,
}) elf.ar_hdr {
    var hdr: elf.ar_hdr = .{
        .ar_name = undefined,
        .ar_date = undefined,
        .ar_uid = undefined,
        .ar_gid = undefined,
        .ar_mode = undefined,
        .ar_size = undefined,
        .ar_fmag = undefined,
    };
    @memset(mem.asBytes(&hdr), 0x20);

    {
        var writer: Io.Writer = .fixed(&hdr.ar_name);
        switch (opts.name) {
            .symtab => |kind| writer.writeAll(switch (kind) {
                .p32 => elf.SYMNAME,
                .p64 => elf.SYM64NAME,
            }) catch unreachable,
            .strtab => writer.print("//", .{}) catch unreachable,
            .name => |x| writer.print("{s}/", .{x}) catch unreachable,
            .name_off => |x| writer.print("/{d}", .{x}) catch unreachable,
        }
    }
    hdr.ar_date[0] = '0';
    hdr.ar_uid[0] = '0';
    hdr.ar_gid[0] = '0';
    hdr.ar_mode[0] = '0';
    {
        var writer: Io.Writer = .fixed(&hdr.ar_size);
        writer.print("{d}", .{opts.size}) catch unreachable;
    }
    hdr.ar_fmag = elf.ARFMAG.*;

    return hdr;
}

const strtab_delimiter = '\n';
pub const max_member_name_len = 15;

pub const ArSymtab = struct {
    symtab: std.ArrayList(Entry) = .empty,
    strtab: StringTable = .{},

    pub fn deinit(ar: *ArSymtab, allocator: Allocator) void {
        ar.symtab.deinit(allocator);
        ar.strtab.deinit(allocator);
    }

    pub fn sort(ar: *ArSymtab) void {
        mem.sort(Entry, ar.symtab.items, {}, Entry.lessThan);
    }

    pub fn size(ar: ArSymtab, kind: Elf.PtrWidth) usize {
        const ptr_size: usize = switch (kind) {
            .p32 => 4,
            .p64 => 8,
        };
        var ss: usize = ptr_size + ar.symtab.items.len * ptr_size;
        for (ar.symtab.items) |entry| {
            ss += ar.strtab.getAssumeExists(entry.off).len + 1;
        }
        return ss;
    }

    pub fn write(ar: ArSymtab, kind: Elf.PtrWidth, elf_file: *Elf, writer: anytype) !void {
        const hdr = setArHdr(.{ .name = .{ .symtab = kind }, .size = @intCast(ar.size(kind)) });
        try writer.writeAll(mem.asBytes(&hdr));

        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        var offsets: std.AutoHashMap(File.Index, u64) = .empty;
        defer offsets.deinit(gpa);
        try offsets.ensureUnusedCapacity(gpa, @intCast(elf_file.objects.items.len + 1));

        if (elf_file.zigObjectPtr()) |zig_object| {
            offsets.putAssumeCapacityNoClobber(zig_object.index, zig_object.output_ar_state.file_off);
        }
        for (elf_file.objects.items) |index| {
            offsets.putAssumeCapacityNoClobber(index, elf_file.file(index).?.object.output_ar_state.file_off);
        }

        // Number of symbols
        switch (kind) {
            .p32 => try writer.writeInt(u32, @intCast(ar.symtab.items.len), .big),
            .p64 => try writer.writeInt(u64, ar.symtab.items.len, .big),
        }

        // Offsets to files
        for (ar.symtab.items) |entry| {
            const off = offsets.get(entry.file_index).?;
            switch (kind) {
                .p32 => try writer.writeInt(u32, math.cast(u32, off) orelse return error.Overflow, .big),
                .p64 => try writer.writeInt(u64, off, .big),
            }
        }

        // Strings
        for (ar.symtab.items) |entry| {
            try writer.print("{s}\x00", .{ar.strtab.getAssumeExists(entry.off)});
        }
    }

    const Format = struct {
        ar: ArSymtab,
        elf_file: *Elf,

        fn default(f: Format, writer: *Io.Writer) Io.Writer.Error!void {
            const ar = f.ar;
            const elf_file = f.elf_file;
            for (ar.symtab.items, 0..) |entry, i| {
                const name = ar.strtab.getAssumeExists(entry.off);
                const file = elf_file.file(entry.file_index).?;
                try writer.print("  {d}: {s} in file({d})({f})\n", .{ i, name, entry.file_index, file.fmtPath() });
            }
        }
    };

    pub fn fmt(ar: ArSymtab, elf_file: *Elf) std.fmt.Alt(Format, Format.default) {
        return .{ .data = .{
            .ar = ar,
            .elf_file = elf_file,
        } };
    }

    const Entry = struct {
        /// Offset into the string table.
        off: u32,
        /// Index of the file defining the global.
        file_index: File.Index,

        pub fn lessThan(ctx: void, lhs: Entry, rhs: Entry) bool {
            _ = ctx;
            if (lhs.off == rhs.off) return lhs.file_index < rhs.file_index;
            return lhs.off < rhs.off;
        }
    };
};

pub const ArStrtab = struct {
    buffer: std.ArrayList(u8) = .empty,

    pub fn deinit(ar: *ArStrtab, allocator: Allocator) void {
        ar.buffer.deinit(allocator);
    }

    pub fn insert(ar: *ArStrtab, allocator: Allocator, name: []const u8) error{OutOfMemory}!u32 {
        const off = @as(u32, @intCast(ar.buffer.items.len));
        try ar.buffer.print(allocator, "{s}/{c}", .{ name, strtab_delimiter });
        return off;
    }

    pub fn size(ar: ArStrtab) usize {
        return ar.buffer.items.len;
    }

    pub fn write(ar: ArStrtab, writer: anytype) !void {
        const hdr = setArHdr(.{ .name = .strtab, .size = @intCast(ar.size()) });
        try writer.writeAll(mem.asBytes(&hdr));
        try writer.writeAll(ar.buffer.items);
    }

    pub fn format(ar: ArStrtab, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{f}", .{std.ascii.hexEscape(ar.buffer.items, .lower)});
    }
};

pub const ArState = struct {
    /// Name offset in the string table.
    name_off: u32 = 0,

    /// File offset of the ar_hdr describing the contributing
    /// object in the archive.
    file_off: u64 = 0,

    /// Total size of the contributing object (excludes ar_hdr).
    size: u64 = 0,
};
