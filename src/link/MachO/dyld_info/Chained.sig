//! Chained fixups (`LC_DYLD_CHAINED_FIXUPS`): how newer systems find the pointers to relocate. The
//! pointers themselves say what they are and where the next one is; the linkedit segment only has the
//! first one of every page and the list of imported symbols. The kernel relocates page by page, when
//! a page is needed.
//!
//! What has to be relocated is collected by `Rebase` and `bind`, which also serve the opcodes for
//! older systems.

const Chained = @This();

const std = @import("std");
const macho = std.macho;
const mem = std.mem;
const Allocator = std.mem.Allocator;

const MachO = @import("../../MachO.sig");
const Rebase = @import("Rebase.sig");
const bind = @import("bind.sig");
const trace = @import("../../../tracy.sig").trace;

fixups: std.ArrayList(Fixup) = .empty,
imports: std.array_hash_map.Auto(Import, void) = .empty,
/// Contents of the load command.
buffer: std.ArrayList(u8) = .empty,

const Fixup = struct {
    segment_id: u8,
    offset: u64,
    bind: ?struct { import: u24, addend: u8 },

    fn lessThan(_: void, lhs: Fixup, rhs: Fixup) bool {
        if (lhs.segment_id != rhs.segment_id) return lhs.segment_id < rhs.segment_id;
        return lhs.offset < rhs.offset;
    }
};

const Import = struct {
    target: MachO.Ref,
    /// Any library may replace the definition.
    is_weak: bool,
    /// Zero if the addend fits in the pointers.
    addend: i64,
};

const Place = struct { segment_id: u8, offset: u64 };

/// Pages of a segment without pointers.
const page_start_none = 0xffff;
/// `BIND_SPECIAL_DYLIB_WEAK_LOOKUP`
const weak_lookup: i16 = -3;

pub fn deinit(chained: *Chained, gpa: Allocator) void {
    chained.fixups.deinit(gpa);
    chained.imports.deinit(gpa);
    chained.buffer.deinit(gpa);
}

/// Whether systems from this version on know the format.
pub fn isDefault(platform: MachO.Platform) bool {
    const Version = struct { major: u16, minor: u8 };
    const simulator = platform.abi == .simulator;
    const first: Version = switch (platform.os_tag) {
        .macos => .{ .major = 13, .minor = 0 },
        .ios => if (simulator) .{ .major = 16, .minor = 0 } else .{ .major = 14, .minor = 0 },
        .tvos => if (simulator) .{ .major = 15, .minor = 0 } else .{ .major = 14, .minor = 0 },
        .watchos => if (simulator) .{ .major = 8, .minor = 0 } else .{ .major = 7, .minor = 0 },
        .visionos => .{ .major = 1, .minor = 0 },
        else => return false,
    };
    const version = platform.version;
    return version.major > first.major or (version.major == first.major and version.minor >= first.minor);
}

/// Whether all pointers of the program are where they can be part of a chain. The linker places the
/// atoms later, so this looks at their alignment.
pub fn isPossible(macho_file: *MachO) bool {
    if (macho_file.getZigObject()) |zo| {
        if (!pointersAreAligned(zo.asFile(), macho_file)) return false;
    }
    for (macho_file.objects.items) |index| {
        if (!pointersAreAligned(macho_file.getFile(index).?, macho_file)) return false;
    }
    return true;
}

fn pointersAreAligned(file: @import("../file.sig").File, macho_file: *MachO) bool {
    for (file.getAtoms()) |atom_index| {
        const atom = file.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        if (atom.getInputSection(macho_file).isZerofill()) continue;
        const alignment = atom.alignment.toByteUnits() orelse 1;
        for (atom.getRelocs(macho_file)) |rel| {
            if (!rel.isPointer()) continue;
            if (alignment < 8 or (rel.offset - atom.off) % 8 != 0) return false;
        }
    }
    return true;
}

/// Makes the contents of the load command. `Rebase`, `Bind`, `WeakBind` and `LazyBind` have their
/// entries already.
pub fn updateSize(chained: *Chained, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = macho_file.base.comp;
    const gpa = comp.gpa;

    // Lazy pointers are in the first list too, and weak symbols in the first or the second.
    var places: std.array_hash_map.Auto(Place, ?bind.Entry) = .empty;
    defer places.deinit(gpa);
    for (macho_file.rebase_section.entries.items) |entry| {
        try places.put(gpa, .{ .segment_id = entry.segment_id, .offset = entry.offset }, null);
    }
    for ([_][]const bind.Entry{
        macho_file.bind_section.entries.items,
        macho_file.lazy_bind_section.entries.items,
        macho_file.weak_bind_section.entries.items,
    }) |entries| for (entries) |entry| {
        // Nobody can replace these, and dyld would not find them.
        if (entry.target.getSymbol(macho_file).?.isLocal()) continue;
        try places.put(gpa, .{ .segment_id = entry.segment_id, .offset = entry.offset }, entry);
    };

    try chained.fixups.ensureTotalCapacityPrecise(gpa, places.count());
    for (places.keys(), places.values()) |place, maybe_entry| {
        var fixup: Fixup = .{ .segment_id = place.segment_id, .offset = place.offset, .bind = null };
        if (maybe_entry) |entry| {
            const inline_addend = std.math.cast(u8, entry.addend);
            const sym = entry.target.getSymbol(macho_file).?;
            const gop = try chained.imports.getOrPut(gpa, .{
                .target = entry.target,
                .is_weak = sym.flags.weak,
                .addend = if (inline_addend != null) 0 else entry.addend,
            });
            fixup.bind = .{
                .import = std.math.cast(u24, gop.index) orelse
                    return comp.link_diags.fail("too many imported symbols for chained fixups; use -no_fixup_chains", .{}),
                .addend = inline_addend orelse 0,
            };
        }
        chained.fixups.appendAssumeCapacity(fixup);
    }
    mem.sort(Fixup, chained.fixups.items, {}, Fixup.lessThan);

    const page_size: u64 = macho_file.getPageSize();
    for (chained.fixups.items) |fixup| {
        if (fixup.offset % 4 == 0 and fixup.offset % page_size <= page_size - 8) continue;
        const seg = macho_file.segments.items[fixup.segment_id];
        return comp.link_diags.fail("the pointer at 0x{x} is not aligned, which chained fixups do not allow; use -no_fixup_chains", .{
            seg.vmaddr + fixup.offset,
        });
    }

    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &chained.buffer);
    defer chained.buffer = allocating.toArrayList();
    chained.write(macho_file, &allocating.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
}

fn write(chained: *Chained, macho_file: *MachO, w: *std.Io.Writer) !void {
    const comp = macho_file.base.comp;
    const gpa = comp.gpa;
    const page_size: u64 = macho_file.getPageSize();
    const segments = macho_file.segments.items;

    // The names of the symbols. The first one is empty.
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, 0);
    const name_offsets = try gpa.alloc(u32, chained.imports.count());
    defer gpa.free(name_offsets);
    const ordinals = try gpa.alloc(i16, chained.imports.count());
    defer gpa.free(ordinals);
    var is_small = true;
    for (chained.imports.keys(), name_offsets, ordinals) |import, *name_offset, *ordinal| {
        const sym = import.target.getSymbol(macho_file).?;
        name_offset.* = std.math.cast(u32, names.items.len) orelse
            return comp.link_diags.fail("the names of imported symbols are too long for chained fixups", .{});
        try names.appendSlice(gpa, sym.getName(macho_file));
        try names.append(gpa, 0);
        ordinal.* = if (import.is_weak) weak_lookup else sym.getBindOrdinal(macho_file);
        // Values from 0xf1 on are the special ones.
        if (import.addend != 0 or ordinal.* > 0xf0 or name_offset.* > std.math.maxInt(u23)) is_small = false;
    }

    const Header = macho.dyld_chained_fixups_header;
    const starts_offset = mem.alignForward(u64, @sizeOf(Header), 8);
    // One offset for every segment, after their number.
    const starts_size = @sizeOf(u32) * (1 + segments.len);
    var end = mem.alignForward(u64, starts_offset + starts_size, 8);
    const first_segment = end;

    const Range = struct { start: usize, end: usize };
    const ranges = try gpa.alloc(Range, segments.len);
    defer gpa.free(ranges);
    {
        var i: usize = 0;
        for (ranges, 0..) |*range, segment_id| {
            range.start = i;
            while (i < chained.fixups.items.len and chained.fixups.items[i].segment_id == segment_id) i += 1;
            range.end = i;
        }
    }
    for (ranges) |range| if (range.start != range.end) {
        end += startsSize(pageCount(chained.fixups.items[range.end - 1], page_size));
        end = mem.alignForward(u64, end, 8);
    };
    const imports_offset = end;
    const import_size: u64 = if (is_small)
        @sizeOf(macho.dyld_chained_import)
    else
        @sizeOf(macho.dyld_chained_import_addend64);
    const symbols_offset = imports_offset + import_size * chained.imports.count();

    try w.writeStruct(@as(Header, .{
        .fixups_version = 0,
        .starts_offset = @intCast(starts_offset),
        .imports_offset = @intCast(imports_offset),
        .symbols_offset = std.math.cast(u32, symbols_offset) orelse
            return comp.link_diags.fail("too many imported symbols for chained fixups; use -no_fixup_chains", .{}),
        .imports_count = @intCast(chained.imports.count()),
        .imports_format = if (is_small) .no_addend else .addend_64,
        .symbols_format = .uncompressed,
    }), .little);
    try w.splatByteAll(0, @intCast(starts_offset - @sizeOf(Header)));

    try w.writeInt(u32, @intCast(segments.len), .little);
    end = first_segment;
    for (ranges) |range| {
        if (range.start == range.end) {
            try w.writeInt(u32, 0, .little);
            continue;
        }
        try w.writeInt(u32, @intCast(end - starts_offset), .little);
        end += startsSize(pageCount(chained.fixups.items[range.end - 1], page_size));
        end = mem.alignForward(u64, end, 8);
    }
    try w.splatByteAll(0, @intCast(first_segment - starts_offset - starts_size));

    const base = macho_file.getTextSegment().vmaddr;
    for (ranges, segments) |range, seg| {
        if (range.start == range.end) continue;
        const fixups = chained.fixups.items[range.start..range.end];
        const page_count = pageCount(fixups[fixups.len - 1], page_size);
        const size = startsSize(page_count);
        try w.writeInt(u32, @intCast(size), .little);
        try w.writeInt(u16, @intCast(page_size), .little);
        // `DYLD_CHAINED_PTR_64`: pointers have the address they get without a slide.
        try w.writeInt(u16, 2, .little);
        try w.writeInt(u64, seg.vmaddr - base, .little);
        // Only for 32-bit programs.
        try w.writeInt(u32, 0, .little);
        try w.writeInt(u16, std.math.cast(u16, page_count) orelse
            return comp.link_diags.fail("segment {s} is too large for chained fixups; use -no_fixup_chains", .{seg.segName()}), .little);
        var i: usize = 0;
        for (0..@intCast(page_count)) |page| {
            const has_fixups = fixups[i].offset / page_size == page;
            try w.writeInt(u16, if (has_fixups) @intCast(fixups[i].offset % page_size) else page_start_none, .little);
            while (i + 1 < fixups.len and fixups[i].offset / page_size == page) i += 1;
        }
        try w.splatByteAll(0, @intCast(mem.alignForward(u64, size, 8) - size));
    }

    for (chained.imports.keys(), name_offsets, ordinals) |import, name_offset, ordinal| {
        const is_weak_import = import.target.getSymbol(macho_file).?.weakRef(macho_file);
        const library: u16 = @bitCast(ordinal);
        if (is_small) {
            try w.writeStruct(@as(macho.dyld_chained_import, .{ .bits = .{
                .lib_ordinal = @truncate(library),
                .weak_import = is_weak_import,
                .name_offset = @intCast(name_offset),
            } }), .little);
        } else {
            try w.writeStruct(@as(macho.dyld_chained_import_addend64, .{
                .bits = .{
                    .lib_ordinal = library,
                    .weak_import = is_weak_import,
                    .name_offset = name_offset,
                },
                .addend = @bitCast(import.addend),
            }), .little);
        }
    }
    try w.writeAll(names.items);
    const written = symbols_offset + names.items.len;
    try w.splatByteAll(0, @intCast(mem.alignForward(u64, written, 8) - written));
}

fn pageCount(last: Fixup, page_size: u64) u64 {
    return last.offset / page_size + 1;
}

/// Size of `dyld_chained_starts_in_segment` with its pages.
fn startsSize(page_count: u64) u64 {
    return 22 + 2 * page_count;
}

/// Turns the pointers in the file, which have the addresses they point to, into links of the chains.
pub fn writePointers(chained: *const Chained, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = macho_file.base.comp;
    const gpa = comp.gpa;
    const page_size: u64 = macho_file.getPageSize();

    var rest: []const Fixup = chained.fixups.items;
    while (rest.len != 0) {
        const segment_id = rest[0].segment_id;
        const count = for (rest, 0..) |fixup, i| {
            if (fixup.segment_id != segment_id) break i;
        } else rest.len;
        const fixups = rest[0..count];
        rest = rest[count..];

        const seg = macho_file.segments.items[segment_id];
        const start = fixups[0].offset;
        const buffer = try gpa.alloc(u8, @intCast(fixups[count - 1].offset + 8 - start));
        defer gpa.free(buffer);
        const len = try macho_file.base.file.?.readPositionalAll(comp.io, buffer, seg.fileoff + start);
        if (len != buffer.len) return error.UnexpectedEndOfFile;

        for (fixups, 0..) |fixup, i| {
            const bytes = buffer[@intCast(fixup.offset - start)..][0..8];
            const is_last = i + 1 == count or fixups[i + 1].offset / page_size != fixup.offset / page_size;
            const next: u12 = if (is_last) 0 else @intCast((fixups[i + 1].offset - fixup.offset) / 4);
            const target = mem.readInt(u64, bytes, .little);
            const pointer = encode(fixup, target, next) orelse
                return comp.link_diags.fail("the pointer at 0x{x} to 0x{x} does not fit in chained fixups; use -no_fixup_chains", .{
                    seg.vmaddr + fixup.offset, target,
                });
            mem.writeInt(u64, bytes, pointer, .little);
        }
        try macho_file.pwriteAll(buffer, seg.fileoff + start);
    }
}

/// Null if the target is out of range.
fn encode(fixup: Fixup, target: u64, next: u12) ?u64 {
    const links = @as(u64, next) << 51;
    if (fixup.bind) |b| {
        return (@as(u64, 1) << 63) | links | (@as(u64, b.addend) << 24) | b.import;
    }
    // The highest byte may have a tag.
    if ((target >> 36) & 0xf_ffff != 0) return null;
    return links | ((target >> 56) << 36) | (target & 0xf_ffff_ffff);
}

test encode {
    const expectEqual = std.testing.expectEqual;
    const Pointer = macho.dyld_chained_ptr_64;
    const plain: Fixup = .{ .segment_id = 0, .offset = 0, .bind = null };
    {
        const pointer: Pointer = @bitCast(encode(plain, 0x7f00_0001_0000_4008, 0x123).?);
        try expectEqual(.rebase, pointer.kind);
        try expectEqual(@as(u12, 0x123), pointer.next);
        try expectEqual(@as(u36, 0x1_0000_4008), pointer.per_kind.rebase.target);
        try expectEqual(@as(u8, 0x7f), pointer.per_kind.rebase.high8);
    }
    try expectEqual(@as(?u64, null), encode(plain, 0x10_0000_0000, 0));
    {
        const pointer: Pointer = @bitCast(encode(.{
            .segment_id = 0,
            .offset = 0,
            .bind = .{ .import = 0x54321, .addend = 0x98 },
        }, 0, 0xfff).?);
        try expectEqual(.bind, pointer.kind);
        try expectEqual(@as(u12, 0xfff), pointer.next);
        try expectEqual(@as(u24, 0x54321), pointer.per_kind.bind.ordinal);
        try expectEqual(@as(u8, 0x98), pointer.per_kind.bind.addend);
    }
}
