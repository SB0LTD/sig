pub fn gcAtoms(elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    var roots: std.ArrayList(*Atom) = .empty;
    defer roots.deinit(gpa);
    var unwind_tables: UnwindTables = .empty;
    defer unwind_tables.deinit(gpa);
    if (elf_file.getTarget().cpu.arch.isArm()) try collectUnwindTables(gpa, &unwind_tables, elf_file);
    try collectRoots(gpa, &roots, elf_file);
    try mark(gpa, &roots, &unwind_tables, elf_file);
    try prune(elf_file);
}

/// The `.ARM.exidx` section of a section with code. Nothing refers to it: it lives as long as the
/// code, and the unwind information and personality routines that it names live with it.
pub const UnwindTables = std.array_hash_map.Auto(Elf.Ref, *Atom);

pub fn collectUnwindTables(gpa: Allocator, tables: *UnwindTables, elf_file: *Elf) !void {
    for (elf_file.objects.items) |index| {
        const object = elf_file.file(index).?.object;
        for (object.atoms_indexes.items) |atom_index| {
            const atom = object.atom(atom_index) orelse continue;
            if (!atom.alive) continue;
            const shdr = atom.inputShdr(elf_file);
            if (shdr.type != elf.SHT.ARM_EXIDX or shdr.link >= object.atoms_indexes.items.len) continue;
            const code = object.atom(object.atoms_indexes.items[shdr.link]) orelse continue;
            try tables.put(gpa, code.ref(), atom);
        }
    }
}

fn collectRoots(gpa: Allocator, roots: *std.ArrayList(*Atom), elf_file: *Elf) !void {
    if (elf_file.linkerDefinedPtr()) |obj| {
        if (obj.entrySymbol(elf_file)) |sym| {
            try markSymbol(sym, gpa, roots, elf_file);
        }
        for (obj.forced_indexes.items) |index| {
            const sym = elf_file.symbol(obj.resolveSymbol(index, elf_file)) orelse continue;
            if (sym.file(elf_file).? == .shared_object) continue;
            try markSymbol(sym, gpa, roots, elf_file);
        }
    }

    if (elf_file.zigObjectPtr()) |zo| {
        for (0..zo.global_symbols.items.len) |i| {
            const ref = zo.resolveSymbol(@intCast(i | ZigObject.global_symbol_bit), elf_file);
            const sym = elf_file.symbol(ref) orelse continue;
            if (sym.file(elf_file).?.index() != zo.index) continue;
            if (sym.flags.@"export") {
                try markSymbol(sym, gpa, roots, elf_file);
            }
        }
    }

    for (elf_file.objects.items) |index| {
        const object = elf_file.file(index).?.object;
        const first_global = object.first_global orelse continue;
        for (0..object.globals().len) |i| {
            const ref = object.resolveSymbol(@intCast(first_global + i), elf_file);
            const sym = elf_file.symbol(ref) orelse continue;
            if (sym.file(elf_file).?.index() != object.index) continue;
            if (sym.flags.@"export") {
                try markSymbol(sym, gpa, roots, elf_file);
            }
        }
    }

    const atomRoots = struct {
        fn atomRoots(
            allocator: Allocator,
            file: File,
            rs: *std.ArrayList(*Atom),
            ef: *Elf,
            kept_sections: []const bool,
        ) !void {
            for (file.atoms()) |atom_index| {
                const atom = file.atom(atom_index) orelse continue;
                if (!atom.alive) continue;

                const shdr = atom.inputShdr(ef);
                const name = atom.name(ef);
                const is_gc_root = blk: {
                    if (shdr.flags.shf.OS.GNU.RETAIN) break :blk true;
                    if (shdr.type == .NOTE or mem.startsWith(u8, name, ".note.")) break :blk true;
                    if (shdr.type == .PREINIT_ARRAY) break :blk true;
                    if (shdr.type == .INIT_ARRAY) break :blk true;
                    if (shdr.type == .FINI_ARRAY) break :blk true;
                    if (mem.startsWith(u8, name, ".ctors")) break :blk true;
                    if (mem.startsWith(u8, name, ".dtors")) break :blk true;
                    if (mem.startsWith(u8, name, ".init")) break :blk true;
                    if (mem.startsWith(u8, name, ".fini")) break :blk true;
                    if (Elf.isCIdentifier(name)) break :blk true;
                    // An atom of ours has the name of its symbol, not of its section.
                    if (file == .zig_object and Elf.isCIdentifier(ef.getShString(shdr.name))) break :blk true;
                    break :blk false;
                };
                if (is_gc_root and markAtom(atom)) try rs.append(allocator, atom);
                if (kept_sections.len != 0 and file == .zig_object and
                    atom.output_section_index < kept_sections.len and
                    kept_sections[atom.output_section_index] and markAtom(atom)) try rs.append(allocator, atom);
                if (!shdr.flags.shf.ALLOC) atom.visited = true;
            }

            // Mark every atom referenced by CIE as alive.
            for (file.cies()) |cie| {
                for (cie.relocs(ef)) |rel| {
                    const ref = file.resolveSymbol(rel.info.sym, ef);
                    const sym = ef.symbol(ref) orelse continue;
                    try markSymbol(sym, allocator, rs, ef);
                }
            }
        }
    }.atomRoots;

    if (elf_file.zigObjectPtr()) |zo| {
        var kept_sections: []bool = &.{};
        defer gpa.free(kept_sections);
        if (elf_file.scriptSections()) |layout| {
            const shdrs = elf_file.sections.items(.shdr);
            kept_sections = try gpa.alloc(bool, shdrs.len);
            for (kept_sections, shdrs) |*kept, shdr|
                kept.* = shdr.flags.shf.ALLOC and layout.keepsSection(elf_file.getShString(shdr.name));
        }
        try atomRoots(gpa, zo.asFile(), roots, elf_file, kept_sections);
    }
    for (elf_file.objects.items) |index| {
        try atomRoots(gpa, elf_file.file(index).?, roots, elf_file, &.{});
    }
    if (elf_file.scriptSections()) |layout| for (layout.placed.items) |p| {
        if (!p.keep) continue;
        const atom = elf_file.atom(p.ref).?;
        if (markAtom(atom)) try roots.append(gpa, atom);
    };
}

fn markSymbol(sym: *Symbol, gpa: Allocator, roots: *std.ArrayList(*Atom), elf_file: *Elf) !void {
    if (sym.mergeSubsection(elf_file)) |msub| {
        msub.alive = true;
        return;
    }
    const atom = sym.atom(elf_file) orelse return;
    if (markAtom(atom)) try roots.append(gpa, atom);
}

fn markAtom(atom: *Atom) bool {
    const already_visited = atom.visited;
    atom.visited = true;
    return atom.alive and !already_visited;
}

/// Marks everything that `atom` refers to. New atoms go to `queue`: call chains in large programs are
/// too deep for recursion.
fn markLive(atom: *Atom, gpa: Allocator, queue: *std.ArrayList(*Atom), elf_file: *Elf) !void {
    assert(atom.visited);
    const file = atom.file(elf_file).?;

    switch (file) {
        .object => |object| {
            for (atom.fdes(object)) |fde| {
                for (fde.relocs(object)[1..]) |rel| {
                    const ref = file.resolveSymbol(rel.info.sym, elf_file);
                    const target_sym = elf_file.symbol(ref) orelse continue;
                    try markSymbol(target_sym, gpa, queue, elf_file);
                }
            }
        },
        else => {},
    }

    for (atom.relocs(elf_file)) |rel| {
        const ref = file.resolveSymbol(rel.info.sym, elf_file);
        const target_sym = elf_file.symbol(ref) orelse continue;
        try markSymbol(target_sym, gpa, queue, elf_file);
    }
}

fn mark(gpa: Allocator, queue: *std.ArrayList(*Atom), unwind_tables: *const UnwindTables, elf_file: *Elf) !void {
    while (queue.pop()) |atom| {
        if (unwind_tables.count() != 0) if (unwind_tables.get(atom.ref())) |table| {
            if (markAtom(table)) try queue.append(gpa, table);
        };
        gc_track_live_log.debug("live atom({f})", .{atom.ref()});
        try markLive(atom, gpa, queue, elf_file);
    }
}

fn pruneInFile(file: File, elf_file: *Elf, opt_writer: ?*std.Io.Writer) std.Io.Writer.Error!void {
    for (file.atoms()) |atom_index| {
        const atom = file.atom(atom_index) orelse continue;
        if (!atom.alive or atom.visited) continue;
        atom.alive = false;
        switch (file) {
            .object => |object| atom.markFdesDead(object),
            else => {},
        }
        if (opt_writer) |w| {
            try w.print("removing unused section {f}:({s})\n", .{ file.fmtPath(), atom.name(elf_file) });
        }
    }
}

fn pruneAll(elf_file: *Elf, opt_writer: ?*std.Io.Writer) std.Io.Writer.Error!void {
    if (elf_file.zigObjectPtr()) |zo| {
        try pruneInFile(zo.asFile(), elf_file, opt_writer);
    }
    for (elf_file.objects.items) |index| {
        try pruneInFile(elf_file.file(index).?, elf_file, opt_writer);
    }
}

fn prune(elf_file: *Elf) !void {
    if (!elf_file.base.print_gc_sections) return pruneAll(elf_file, null) catch unreachable;
    const comp = elf_file.base.comp;
    var buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(comp.io, &buffer);
    const w = &stdout_writer.interface;
    // The sections are pruned either way; only the listing can fail.
    pruneAll(elf_file, w) catch return comp.link_diags.fail("cannot write the --print-gc-sections listing", .{});
    w.flush() catch return comp.link_diags.fail("cannot write the --print-gc-sections listing", .{});
}

const std = @import("std");
const assert = std.safety.assert;
const elf = std.elf;
const gc_track_live_log = std.log.scoped(.gc_track_live);
const mem = std.mem;

const Allocator = mem.Allocator;
const Atom = @import("Atom.sig");
const Elf = @import("../Elf.sig");
const File = @import("file.sig").File;
const Symbol = @import("Symbol.sig");
const ZigObject = @import("ZigObject.sig");
