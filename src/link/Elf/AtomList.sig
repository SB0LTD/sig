value: i64 = 0,
size: u64 = 0,
alignment: Atom.Alignment = .@"1",
output_section_index: u32 = 0,
// atoms: std.ArrayList(Elf.Ref) = .empty,
atoms: std.array_hash_map.Auto(Elf.Ref, void) = .empty,

dirty: bool = true,

pub fn deinit(list: *AtomList, allocator: Allocator) void {
    list.atoms.deinit(allocator);
}

pub fn address(list: AtomList, elf_file: *Elf) i64 {
    const shdr = elf_file.sections.items(.shdr)[list.output_section_index];
    return @as(i64, @intCast(shdr.addr)) + list.value;
}

pub fn offset(list: AtomList, elf_file: *Elf) u64 {
    const shdr = elf_file.sections.items(.shdr)[list.output_section_index];
    return shdr.offset + @as(u64, @intCast(list.value));
}

pub fn updateSize(list: *AtomList, elf_file: *Elf) void {
    assert(list.dirty);
    for (list.atoms.keys()) |ref| {
        const atom_ptr = elf_file.atom(ref).?;
        assert(atom_ptr.alive);
        const off = atom_ptr.alignment.forward(list.size);
        const padding = off - list.size;
        atom_ptr.value = @intCast(off);
        list.size += padding + atom_ptr.size;
        list.alignment = list.alignment.max(atom_ptr.alignment);
    }
}

pub fn allocate(list: *AtomList, elf_file: *Elf) !void {
    assert(list.dirty);

    const alloc_res = try elf_file.allocateChunk(.{
        .shndx = list.output_section_index,
        .size = list.size,
        .alignment = list.alignment,
        .requires_padding = false,
    });
    list.value = @intCast(alloc_res.value);

    log.debug("allocated atom_list({d}) at 0x{x}", .{ list.output_section_index, list.address(elf_file) });

    const slice = elf_file.sections.slice();
    const shdr = &slice.items(.shdr)[list.output_section_index];
    const last_atom_ref = &slice.items(.last_atom)[list.output_section_index];

    const expand_section = if (elf_file.atom(alloc_res.placement)) |placement_atom|
        placement_atom.nextAtom(elf_file) == null
    else
        true;
    if (expand_section) last_atom_ref.* = list.lastAtom(elf_file).ref();
    shdr.addralign = @max(shdr.addralign, list.alignment.toByteUnits().?);

    // This currently ignores Thunks as valid chunks.
    {
        var idx: usize = 0;
        while (idx < list.atoms.keys().len) : (idx += 1) {
            const curr_atom_ptr = elf_file.atom(list.atoms.keys()[idx]).?;
            if (idx > 0) {
                curr_atom_ptr.prev_atom_ref = list.atoms.keys()[idx - 1];
            }
            if (idx + 1 < list.atoms.keys().len) {
                curr_atom_ptr.next_atom_ref = list.atoms.keys()[idx + 1];
            }
        }
    }

    if (elf_file.atom(alloc_res.placement)) |placement_atom| {
        list.firstAtom(elf_file).prev_atom_ref = placement_atom.ref();
        list.lastAtom(elf_file).next_atom_ref = placement_atom.next_atom_ref;
        placement_atom.next_atom_ref = list.firstAtom(elf_file).ref();
    }

    // If we had a link from Atom to parent AtomList we would not need to
    // update Atom's value or osec index.
    for (list.atoms.keys()) |ref| {
        const atom_ptr = elf_file.atom(ref).?;
        atom_ptr.output_section_index = list.output_section_index;
        atom_ptr.value += list.value;
    }

    list.dirty = false;
}

pub const Undefs = std.array_hash_map.Auto(Elf.SymbolResolver.Index, std.ArrayList(Elf.Ref));

pub fn write(list: *const AtomList, buffer: *std.Io.Writer.Allocating, undefs: *Undefs, elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const io = comp.io;
    const osec = elf_file.sections.items(.shdr)[list.output_section_index];
    assert(osec.type != .NOBITS);
    assert(!list.dirty);

    log.debug("writing atoms in section '{s}'", .{elf_file.getShString(osec.name)});

    const list_size = math.cast(usize, list.size) orelse return error.Overflow;
    try buffer.writer.splatByteAll(0, list_size);

    if (!osec.flags.shf.ALLOC) {
        defer buffer.clearRetainingCapacity();
        try list.writeNonAlloc(buffer.written(), undefs, elf_file);
        return elf_file.base.file.?.writePositionalAll(io, buffer.written(), list.offset(elf_file));
    }

    for (list.atoms.keys()) |ref| {
        const atom_ptr = elf_file.atom(ref).?;
        assert(atom_ptr.alive);

        const off = math.cast(usize, atom_ptr.value - list.value) orelse return error.Overflow;
        const size = math.cast(usize, atom_ptr.size) orelse return error.Overflow;

        log.debug("  atom({f}) at 0x{x}", .{ ref, list.offset(elf_file) + off });

        // A linker script can put zero-initialized data between other data.
        if (atom_ptr.inputShdr(elf_file).type == .NOBITS) continue;
        const out_code = buffer.written()[off..][0..size];
        try copyCode(ref, out_code, elf_file);
        try atom_ptr.resolveRelocsAlloc(elf_file, out_code);
    }

    try elf_file.base.file.?.writePositionalAll(io, buffer.written(), list.offset(elf_file));
    buffer.clearRetainingCapacity();
}

fn copyCode(ref: Elf.Ref, out: []u8, elf_file: *Elf) !void {
    const object = elf_file.file(ref.file).?.object;
    const code = try object.codeDecompressAlloc(elf_file, ref.index);
    defer elf_file.base.comp.gpa.free(code);
    @memcpy(out, code);
}

fn writeNonAllocAtom(ref: Elf.Ref, out: []u8, undefs: *Undefs, elf_file: *Elf) !void {
    try copyCode(ref, out, elf_file);
    try elf_file.atom(ref).?.resolveRelocsNonAlloc(elf_file, out, undefs);
}

/// Several atoms of a section that is not loaded, mostly debug information. Their relocations have no
/// effect outside of their own bytes, so the parts are written at the same time.
const Part = struct {
    atoms: []const Elf.Ref,
    undefs: Undefs = .empty,
    err: ?anyerror = null,

    /// Bytes for which another task is worth it.
    const min_size = 1024 * 1024;

    fn run(part: *Part, list: *const AtomList, out: []u8, elf_file: *Elf) void {
        for (part.atoms) |ref| {
            const atom_ptr = elf_file.atom(ref).?;
            assert(atom_ptr.alive);
            // A linker script can put zero-initialized data between other data.
            if (atom_ptr.inputShdr(elf_file).type == .NOBITS) continue;
            const off: usize = @intCast(atom_ptr.value - list.value);
            const size: usize = @intCast(atom_ptr.size);
            writeNonAllocAtom(ref, out[off..][0..size], &part.undefs, elf_file) catch |err| switch (err) {
                // The message is there already; the others may have more to say.
                error.RelocFailure => part.err = err,
                else => {
                    part.err = err;
                    return;
                },
            };
        }
    }
};

/// `out` is the space of the whole list, which fits into memory.
fn writeNonAlloc(list: *const AtomList, out: []u8, undefs: *Undefs, elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;

    var parts: std.ArrayList(Part) = .empty;
    defer {
        for (parts.items) |*part| {
            for (part.undefs.values()) |*refs| refs.deinit(gpa);
            part.undefs.deinit(gpa);
        }
        parts.deinit(gpa);
    }
    const refs = list.atoms.keys();
    var first: usize = 0;
    var part_size: u64 = 0;
    for (refs, 1..) |ref, end| {
        part_size += elf_file.atom(ref).?.size;
        if (part_size < Part.min_size and end < refs.len) continue;
        try parts.append(gpa, .{ .atoms = refs[first..end] });
        first = end;
        part_size = 0;
    }

    var group: std.Io.Group = .init;
    for (parts.items) |*part| group.async(io, Part.run, .{ part, list, out, elf_file });
    try group.await(io);

    // In the order of the atoms, so that messages do not depend on which task was faster.
    var failure: ?anyerror = null;
    for (parts.items) |*part| {
        if (part.err) |err| {
            if (err != error.RelocFailure) return err;
            failure = err;
        }
        for (part.undefs.keys(), part.undefs.values()) |index, part_refs| {
            const gop = try undefs.getOrPut(gpa, index);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.appendSlice(gpa, part_refs.items);
        }
    }
    if (failure) |err| return err;
}

pub fn writeRelocatable(list: AtomList, allocator: Allocator, buffer: *std.ArrayList(u8), elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;
    const osec = elf_file.sections.items(.shdr)[list.output_section_index];
    assert(osec.type != .NOBITS);

    log.debug("writing atoms in section '{s}'", .{elf_file.getShString(osec.name)});

    const list_size = math.cast(usize, list.size) orelse return error.Overflow;
    try buffer.ensureUnusedCapacity(allocator, list_size);
    buffer.appendNTimesAssumeCapacity(0, list_size);

    for (list.atoms.keys()) |ref| {
        const atom_ptr = elf_file.atom(ref).?;
        assert(atom_ptr.alive);

        const off = math.cast(usize, atom_ptr.value - list.value) orelse return error.Overflow;
        const size = math.cast(usize, atom_ptr.size) orelse return error.Overflow;

        log.debug("  atom({f}) at 0x{x}", .{ ref, list.offset(elf_file) + off });

        const object = atom_ptr.file(elf_file).?.object;
        const code = try object.codeDecompressAlloc(elf_file, ref.index);
        defer gpa.free(code);
        const out_code = buffer.items[off..][0..size];
        @memcpy(out_code, code);
    }

    try elf_file.base.file.?.writePositionalAll(io, buffer.items, list.offset(elf_file));
    buffer.clearRetainingCapacity();
}

pub fn firstAtom(list: AtomList, elf_file: *Elf) *Atom {
    assert(list.atoms.keys().len > 0);
    return elf_file.atom(list.atoms.keys()[0]).?;
}

pub fn lastAtom(list: AtomList, elf_file: *Elf) *Atom {
    assert(list.atoms.keys().len > 0);
    return elf_file.atom(list.atoms.keys()[list.atoms.keys().len - 1]).?;
}

const Format = struct {
    atom_list: AtomList,
    elf_file: *Elf,

    fn default(f: Format, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const list = f.atom_list;
        try writer.print("list : @{x} : shdr({d}) : align({x}) : size({x})", .{
            list.address(f.elf_file),
            list.output_section_index,
            list.alignment.toByteUnits() orelse 0,
            list.size,
        });
        try writer.writeAll(" : atoms{ ");
        for (list.atoms.keys(), 0..) |ref, i| {
            try writer.print("{f}", .{ref});
            if (i < list.atoms.keys().len - 1) try writer.writeAll(", ");
        }
        try writer.writeAll(" }");
    }
};

pub fn fmt(atom_list: AtomList, elf_file: *Elf) std.fmt.Alt(Format, Format.default) {
    return .{ .data = .{ .atom_list = atom_list, .elf_file = elf_file } };
}

const assert = std.safety.assert;
const elf = std.elf;
const log = std.log.scoped(.link);
const math = std.math;
const std = @import("std");

const Allocator = std.mem.Allocator;
const Atom = @import("Atom.sig");
const AtomList = @This();
const Elf = @import("../Elf.sig");
const Object = @import("Object.sig");
