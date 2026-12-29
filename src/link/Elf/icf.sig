//! Identical code folding (`--icf`): functions with the same instructions that refer to the same things
//! share one copy.
//!
//! All functions that look the same without the targets of their relocations start in one class. A
//! class is split as long as two members refer to different classes, so functions that call themselves
//! or each other can be equal as well. Only sections of input objects with code take part.

const Functions = std.array_hash_map.Auto(Elf.Ref, Function);

const Function = struct {
    /// Equal for all members of a class.
    id: u64,
    next: u64 = 0,
};

/// Runs when it is known which sections are part of the output, before they get their places.
pub fn run(elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;

    var tables: gc.UnwindTables = .empty;
    defer tables.deinit(gpa);
    if (elf_file.getTarget().cpu.arch.isArm()) try gc.collectUnwindTables(gpa, &tables, elf_file);

    var functions: Functions = .empty;
    defer functions.deinit(gpa);
    try collect(elf_file, &functions, &tables);
    if (functions.count() < 2) return;

    var number_of_classes = try countClasses(gpa, functions.values());
    while (true) {
        for (functions.keys(), functions.values()) |ref, *function| {
            function.next = refine(elf_file, &functions, ref, function.id);
        }
        for (functions.values()) |*function| function.id = function.next;
        const count = try countClasses(gpa, functions.values());
        if (count == number_of_classes) break;
        number_of_classes = count;
    }
    if (number_of_classes == functions.count()) return;
    try fold(elf_file, &functions, &tables);
}

fn countClasses(gpa: Allocator, functions: []const Function) !usize {
    var ids: std.array_hash_map.Auto(u64, void) = .empty;
    defer ids.deinit(gpa);
    for (functions) |function| try ids.put(gpa, function.id, {});
    return ids.count();
}

fn collect(elf_file: *Elf, functions: *Functions, tables: *const gc.UnwindTables) !void {
    const gpa = elf_file.base.comp.gpa;

    // Functions whose address the program may compare with others.
    var significant: std.array_hash_map.Auto(Elf.Ref, void) = .empty;
    defer significant.deinit(gpa);
    const is_safe = elf_file.base.comp.config.icf == .safe;
    if (is_safe) try collectSignificant(elf_file, &significant);

    // Where the linker script puts them.
    var places: std.array_hash_map.Auto(Elf.Ref, u32) = .empty;
    defer places.deinit(gpa);
    if (elf_file.scriptSections()) |script| for (script.placed.items) |p| {
        const match = p.match orelse continue;
        try places.put(gpa, p.ref, match.command);
    };

    for (elf_file.objects.items) |index| {
        const object = elf_file.file(index).?.object;
        if (is_safe and findAddressTable(object) == null) continue;
        for (object.atoms_indexes.items) |atom_index| {
            const atom = object.atom(atom_index) orelse continue;
            if (!atom.alive or atom.size == 0) continue;
            const shdr = atom.inputShdr(elf_file);
            const shf = shdr.flags.shf;
            if (!shf.ALLOC or !shf.EXECINSTR or shf.WRITE or shdr.type != .PROGBITS) continue;
            const name = atom.name(elf_file);
            // Sections that make up one function together, and those between `__start_` and `__stop_`.
            if (mem.eql(u8, name, ".init") or mem.eql(u8, name, ".fini") or Elf.isCIdentifier(name)) continue;
            if (is_safe and significant.contains(atom.ref())) continue;
            if (!hasPlainUnwindInfo(elf_file, object, atom, tables)) continue;

            var hasher: std.hash.Wyhash = .init(0);
            if (places.get(atom.ref())) |command| {
                hasher.update(mem.asBytes(&command));
            } else {
                hasher.update(if (mem.startsWith(u8, name, ".text.")) ".text" else name);
            }
            const code = try object.codeDecompressAlloc(elf_file, atom_index);
            defer gpa.free(code);
            hasher.update(mem.asBytes(&atom.size));
            hasher.update(code);
            for (atom.relocs(elf_file)) |rel| hashReloc(&hasher, rel, rel.offset);
            for (atom.fdes(object)) |fde| hasher.update(fde.data(object)[8..]);
            if (tables.get(atom.ref())) |table| {
                const words = try object.codeDecompressAlloc(elf_file, table.atom_index);
                defer gpa.free(words);
                hasher.update(words[4..8]);
            }
            try functions.put(gpa, atom.ref(), .{ .id = hasher.final() });
        }
    }
}

fn hashReloc(hasher: *std.hash.Wyhash, rel: elf.Elf64.Rela, offset: u64) void {
    hasher.update(mem.asBytes(&offset));
    hasher.update(mem.asBytes(&@as(u32, rel.info.type)));
    hasher.update(mem.asBytes(&rel.addend));
}

/// Tables of exception handlers name places in one copy of a function; functions with them stay.
fn hasPlainUnwindInfo(elf_file: *Elf, object: *Object, atom: *const Atom, tables: *const gc.UnwindTables) bool {
    for (atom.fdes(object)) |fde| {
        for (fde.relocs(object)) |rel| {
            const sym = elf_file.symbol(object.resolveSymbol(rel.info.sym, elf_file)) orelse return false;
            const target = sym.atom(elf_file) orelse return false;
            if (!target.ref().eql(atom.ref())) return false;
        }
    }
    const table = tables.get(atom.ref()) orelse return true;
    // One entry with the instructions in place.
    return table.size == 8 and table.relocs(elf_file).len == 1;
}

/// The section in which a compiler lists the symbols whose addresses matter.
fn findAddressTable(object: *const Object) ?u32 {
    for (object.shdrs.items, 0..) |shdr, i| {
        if (shdr.type == elf.SHT.LLVM_ADDRSIG) return @intCast(i);
    }
    return null;
}

fn collectSignificant(elf_file: *Elf, significant: *std.array_hash_map.Auto(Elf.Ref, void)) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const add = struct {
        fn put(ef: *Elf, set: *std.array_hash_map.Auto(Elf.Ref, void), ref: Elf.Ref) !void {
            const sym = ef.symbol(ref) orelse return;
            const atom = sym.atom(ef) orelse return;
            try set.put(ef.base.comp.gpa, atom.ref(), {});
        }
    }.put;
    for (elf_file.objects.items) |index| {
        const object = elf_file.file(index).?.object;
        for (object.symbols.items) |sym| {
            if (!sym.flags.@"export") continue;
            const atom = sym.atom(elf_file) orelse continue;
            try significant.put(gpa, atom.ref(), {});
        }
        const shndx = findAddressTable(object) orelse continue;
        const table = try object.preadShdrContentsAlloc(gpa, comp.io, elf_file.fileHandle(object.file_handle), shndx);
        defer gpa.free(table);
        var reader: std.Io.Reader = .fixed(table);
        while (reader.seek < table.len) {
            const sym_index = reader.takeLeb128(u32) catch
                return elf_file.failFile(index, "corrupt list of significant addresses", .{});
            if (sym_index >= object.symtab.items.len)
                return elf_file.failFile(index, "corrupt list of significant addresses", .{});
            try add(elf_file, significant, object.resolveSymbol(sym_index, elf_file));
        }
    }
    // Self-hosted code does not say what it does with an address.
    if (elf_file.zigObjectPtr()) |zo| for (zo.atoms_indexes.items) |atom_index| {
        const atom = zo.atom(atom_index) orelse continue;
        if (!atom.alive) continue;
        for (atom.relocs(elf_file)) |rel| try add(elf_file, significant, zo.resolveSymbol(rel.info.sym, elf_file));
    };
}

/// What a relocation refers to: equal for the same place in functions of one class.
const Target = struct {
    kind: enum(u64) { symbol, merged, section, function },
    first: u64,
    second: u64 = 0,
    value: i64 = 0,

    fn of(elf_file: *Elf, functions: *const Functions, file: File, rel: elf.Elf64.Rela) Target {
        const ref = file.resolveSymbol(rel.info.sym, elf_file);
        const by_symbol: Target = .{ .kind = .symbol, .first = ref.index, .second = ref.file };
        const sym = elf_file.symbol(ref) orelse return by_symbol;
        // Another definition may take its place when the program starts.
        if (sym.flags.import or sym.isIFunc(elf_file)) return by_symbol;
        if (sym.mergeSubsection(elf_file) != null)
            return .{ .kind = .merged, .first = sym.ref.index, .second = sym.ref.file, .value = sym.value };
        const atom = sym.atom(elf_file) orelse return by_symbol;
        if (functions.get(atom.ref())) |function|
            return .{ .kind = .function, .first = function.id, .value = sym.value };
        return .{ .kind = .section, .first = atom.ref().index, .second = atom.ref().file, .value = sym.value };
    }
};

fn refine(elf_file: *Elf, functions: *const Functions, ref: Elf.Ref, id: u64) u64 {
    const atom = elf_file.atom(ref).?;
    const file = atom.file(elf_file).?;
    var hasher: std.hash.Wyhash = .init(id);
    for (atom.relocs(elf_file)) |rel| {
        hasher.update(mem.asBytes(&Target.of(elf_file, functions, file, rel)));
    }
    for (atom.fdes(file.object)) |fde| for (fde.relocs(file.object)) |rel| {
        hashReloc(&hasher, rel, rel.offset - fde.offset);
        hasher.update(mem.asBytes(&Target.of(elf_file, functions, file, rel)));
    };
    return hasher.final();
}

/// Compares what the hashes were made of.
fn areEqual(elf_file: *Elf, functions: *const Functions, a: *const Atom, b: *const Atom) !bool {
    const gpa = elf_file.base.comp.gpa;
    const a_file = a.file(elf_file).?;
    const b_file = b.file(elf_file).?;
    if (a.size != b.size) return false;
    if (!relocsAreEqual(elf_file, functions, a_file, b_file, a.relocs(elf_file), b.relocs(elf_file), 0, 0)) return false;

    const a_fdes = a.fdes(a_file.object);
    const b_fdes = b.fdes(b_file.object);
    if (a_fdes.len != b_fdes.len) return false;
    for (a_fdes, b_fdes) |x, y| {
        if (!mem.eql(u8, x.data(a_file.object)[8..], y.data(b_file.object)[8..])) return false;
        if (!x.cie(a_file.object).eql(y.cie(b_file.object), elf_file)) return false;
        const x_relocs = x.relocs(a_file.object);
        const y_relocs = y.relocs(b_file.object);
        if (!relocsAreEqual(elf_file, functions, a_file, b_file, x_relocs, y_relocs, x.offset, y.offset)) return false;
    }

    const a_code = try a_file.object.codeDecompressAlloc(elf_file, a.atom_index);
    defer gpa.free(a_code);
    const b_code = try b_file.object.codeDecompressAlloc(elf_file, b.atom_index);
    defer gpa.free(b_code);
    return mem.eql(u8, a_code, b_code);
}

fn relocsAreEqual(
    elf_file: *Elf,
    functions: *const Functions,
    a_file: File,
    b_file: File,
    a: []const elf.Elf64.Rela,
    b: []const elf.Elf64.Rela,
    a_start: u64,
    b_start: u64,
) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.offset - a_start != y.offset - b_start) return false;
        if (x.info.type != y.info.type or x.addend != y.addend) return false;
        const x_target: Target = .of(elf_file, functions, a_file, x);
        const y_target: Target = .of(elf_file, functions, b_file, y);
        if (!std.meta.eql(x_target, y_target)) return false;
    }
    return true;
}

fn fold(elf_file: *Elf, functions: *const Functions, tables: *const gc.UnwindTables) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    var leaders: std.array_hash_map.Auto(u64, Elf.Ref) = .empty;
    defer leaders.deinit(gpa);
    var folded: std.array_hash_map.Auto(Elf.Ref, Elf.Ref) = .empty;
    defer folded.deinit(gpa);

    for (functions.keys(), functions.values()) |ref, function| {
        const gop = try leaders.getOrPut(gpa, function.id);
        if (!gop.found_existing) {
            gop.value_ptr.* = ref;
            continue;
        }
        const leader = elf_file.atom(gop.value_ptr.*).?;
        if (!try areEqual(elf_file, functions, leader, elf_file.atom(ref).?)) continue;
        try folded.put(gpa, ref, gop.value_ptr.*);
    }
    if (folded.count() == 0) return;

    for (folded.keys(), folded.values()) |ref, leader_ref| {
        const atom = elf_file.atom(ref).?;
        const leader = elf_file.atom(leader_ref).?;
        leader.alignment = leader.alignment.max(atom.alignment);
        atom.alive = false;
        atom.markFdesDead(atom.file(elf_file).?.object);
        if (tables.get(ref)) |table| table.alive = false;
    }
    for (elf_file.objects.items) |index| {
        for (elf_file.file(index).?.object.symbols.items) |*sym| {
            if (sym.flags.merge_subsection) continue;
            sym.ref = folded.get(sym.ref) orelse continue;
            sym.flags.folded = true;
        }
    }

    if (!elf_file.opts.print_icf_sections) return;
    var buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(comp.io, &buffer);
    printFolded(elf_file, &folded, &stdout_writer.interface) catch
        return comp.link_diags.fail("cannot write the --print-icf-sections listing", .{});
}

fn printFolded(elf_file: *Elf, folded: *const std.array_hash_map.Auto(Elf.Ref, Elf.Ref), w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (folded.keys(), folded.values()) |ref, leader_ref| {
        const atom = elf_file.atom(ref).?;
        const leader = elf_file.atom(leader_ref).?;
        try w.print("folding section {f}:({s}) into {f}:({s})\n", .{
            atom.file(elf_file).?.fmtPath(),
            atom.name(elf_file),
            leader.file(elf_file).?.fmtPath(),
            leader.name(elf_file),
        });
    }
    try w.flush();
}

const std = @import("std");
const elf = std.elf;
const mem = std.mem;
const Allocator = mem.Allocator;

const Atom = @import("Atom.sig");
const Elf = @import("../Elf.sig");
const File = @import("file.sig").File;
const Object = @import("Object.sig");
const gc = @import("gc.sig");
