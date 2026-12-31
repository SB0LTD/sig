data: std.ArrayList(u8) = .empty,
/// Externally owned memory.
basename: []const u8,
index: File.Index,

symtab: std.MultiArrayList(Nlist) = .empty,
strtab: StringTable = .{},

symbols: std.ArrayList(Symbol) = .empty,
symbols_extra: std.ArrayList(u32) = .empty,
globals: std.ArrayList(MachO.SymbolResolver.Index) = .empty,
/// Maps string index (so name) into nlist index for the global symbol defined within this
/// module.
globals_lookup: std.AutoHashMapUnmanaged(u32, u32) = .empty,
atoms: std.ArrayList(Atom) = .empty,
atoms_indexes: std.ArrayList(Atom.Index) = .empty,
atoms_extra: std.ArrayList(u32) = .empty,

/// Table of tracked LazySymbols.
lazy_syms: LazySymbolTable = .empty,

/// Table of tracked Navs.
navs: NavTable = .empty,

/// Table of tracked Uavs.
uavs: UavTable = .empty,

/// Contents of the atoms in other sections than ours, indexed by Atom.Index: initializers of
/// thread-local variables, and whatever has a `linksection`. `flush` lays out these sections.
atom_contents: AtomContentsTable = .empty,

/// A table of relocations.
relocs: RelocationTable = .empty,

/// How to find the callers of our functions, see `collectUnwindInfo`.
unwind: zig_unwind.Table = .{},

dwarf: ?Dwarf = null,

output_symtab_ctx: MachO.SymtabCtx = .{},
output_ar_state: Archive.ArState = .{},

debug_strtab_dirty: bool = false,
debug_abbrev_dirty: bool = false,
debug_aranges_dirty: bool = false,
debug_info_header_dirty: bool = false,
debug_line_header_dirty: bool = false,

pub fn init(self: *ZigObject, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = macho_file.base.comp;
    const gpa = comp.gpa;

    try self.atoms.append(gpa, .{ .extra = try self.addAtomExtra(gpa, .{}) }); // null input section
    try self.strtab.buffer.append(gpa, 0);

    switch (comp.config.debug_format) {
        .strip => {},
        .dwarf => |v| {
            self.dwarf = Dwarf.init(&macho_file.base, v);
            self.debug_strtab_dirty = true;
            self.debug_abbrev_dirty = true;
            self.debug_aranges_dirty = true;
            self.debug_info_header_dirty = true;
            self.debug_line_header_dirty = true;
        },
        .code_view, .nsdi => unreachable,
    }
}

pub fn deinit(self: *ZigObject, allocator: Allocator) void {
    self.data.deinit(allocator);
    self.symtab.deinit(allocator);
    self.strtab.deinit(allocator);
    self.symbols.deinit(allocator);
    self.symbols_extra.deinit(allocator);
    self.globals.deinit(allocator);
    self.globals_lookup.deinit(allocator);
    self.atoms.deinit(allocator);
    self.atoms_indexes.deinit(allocator);
    self.atoms_extra.deinit(allocator);

    for (self.navs.values()) |*meta| {
        meta.exports.deinit(allocator);
    }
    self.navs.deinit(allocator);

    self.lazy_syms.deinit(allocator);

    for (self.uavs.values()) |*meta| {
        meta.exports.deinit(allocator);
    }
    self.uavs.deinit(allocator);

    for (self.relocs.items) |*list| {
        list.deinit(allocator);
    }
    self.relocs.deinit(allocator);

    for (self.atom_contents.values()) |*contents| {
        contents.deinit(allocator);
    }
    self.atom_contents.deinit(allocator);
    self.unwind.deinit(allocator);

    if (self.dwarf) |*dwarf| {
        dwarf.deinit();
    }
}

fn newSymbol(self: *ZigObject, allocator: Allocator, name: MachO.String, args: struct {
    type: u8 = macho.N_UNDF | macho.N_EXT,
    desc: u16 = 0,
}) !Symbol.Index {
    try self.symtab.ensureUnusedCapacity(allocator, 1);
    try self.symbols.ensureUnusedCapacity(allocator, 1);
    try self.symbols_extra.ensureUnusedCapacity(allocator, @sizeOf(Symbol.Extra));
    try self.globals.ensureUnusedCapacity(allocator, 1);

    const index = self.addSymbolAssumeCapacity();
    const symbol = &self.symbols.items[index];
    symbol.name = name;
    symbol.extra = self.addSymbolExtraAssumeCapacity(.{});

    const nlist_idx: u32 = @intCast(self.symtab.addOneAssumeCapacity());
    self.symtab.set(nlist_idx, .{
        .nlist = .{
            .n_strx = name.pos,
            .n_type = @bitCast(args.type),
            .n_sect = 0,
            .n_desc = @bitCast(args.desc),
            .n_value = 0,
        },
        .size = 0,
        .atom = 0,
    });
    symbol.nlist_idx = nlist_idx;

    self.globals.appendAssumeCapacity(0);

    return index;
}

fn newAtom(self: *ZigObject, allocator: Allocator, name: MachO.String, macho_file: *MachO) !Atom.Index {
    try self.atoms.ensureUnusedCapacity(allocator, 1);
    try self.atoms_extra.ensureUnusedCapacity(allocator, @sizeOf(Atom.Extra));
    try self.atoms_indexes.ensureUnusedCapacity(allocator, 1);
    try self.relocs.ensureUnusedCapacity(allocator, 1);

    const index = self.addAtomAssumeCapacity();
    self.atoms_indexes.appendAssumeCapacity(index);
    const atom = self.getAtom(index).?;
    atom.name = name;

    const relocs_index = @as(u32, @intCast(self.relocs.items.len));
    self.relocs.addOneAssumeCapacity().* = .empty;
    atom.addExtra(.{ .rel_index = relocs_index, .rel_count = 0 }, macho_file);

    return index;
}

fn newSymbolWithAtom(self: *ZigObject, allocator: Allocator, name: MachO.String, macho_file: *MachO) !Symbol.Index {
    const atom_index = try self.newAtom(allocator, name, macho_file);
    const sym_index = try self.newSymbol(allocator, name, .{ .type = macho.N_SECT });
    const sym = &self.symbols.items[sym_index];
    sym.atom_ref = .{ .index = atom_index, .file = self.index };
    self.symtab.items(.atom)[sym.nlist_idx] = atom_index;
    return sym_index;
}

pub fn getAtomData(self: ZigObject, macho_file: *MachO, atom: Atom, buffer: []u8) !void {
    assert(atom.file == self.index);
    assert(atom.size == buffer.len);
    const isec = atom.getInputSection(macho_file);
    assert(!isec.isZerofill());

    const comp = macho_file.base.comp;
    const io = comp.io;

    if (self.atom_contents.get(atom.atom_index)) |contents| {
        @memcpy(buffer, contents.data);
        return;
    }

    switch (isec.type()) {
        macho.S_THREAD_LOCAL_VARIABLES => {
            @memset(buffer, 0);
        },
        else => {
            const sect = macho_file.sections.items(.header)[atom.out_n_sect];
            const file_offset = sect.offset + atom.value;
            const amt = try macho_file.base.file.?.readPositionalAll(io, buffer, file_offset);
            if (amt != buffer.len) return error.InputOutput;
        },
    }
}

/// Reads from the code of every function what its frame looks like. Every one gets a record, so that
/// none is taken for a part of the function before it.
pub fn collectUnwindInfo(self: *ZigObject, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = macho_file.base.comp;
    const arch: zig_unwind.Arch = switch (macho_file.getTarget().cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        else => unreachable,
    };
    const wanted = comp.config.any_unwind_tables;

    self.unwind.clear();
    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive() or atom.size == 0) continue;
        const sect = macho_file.sections.items(.header)[atom.out_n_sect];
        if (!sect.isCode()) continue;

        var code_buffer: [zig_unwind.max_prologue]u8 = undefined;
        const code = code_buffer[0..@intCast(@min(atom.size, code_buffer.len))];
        if (self.atom_contents.get(atom_index)) |contents| {
            @memcpy(code, contents.data[0..code.len]);
        } else if (wanted) {
            const amt = try macho_file.base.file.?.readPositionalAll(comp.io, code, sect.offset + atom.value);
            if (amt != code.len) return error.InputOutput;
        }

        var buffer: [zig_unwind.max_instructions]u8 = undefined;
        const description: zig_unwind.Description = if (wanted)
            zig_unwind.describe(arch, code, &buffer)
        else
            .{ .encoding = 0 };
        try self.unwind.add(comp.gpa, description, .{
            .atom = atom_index,
            .length = try macho_file.cast(u32, atom.size),
            .file = self.index,
        });
    }
}

/// Our functions are the last in `__LD,__compact_unwind`.
pub fn writeCompactUnwindRelocatable(self: *ZigObject, macho_file: *MachO) error{Overflow}!void {
    const nsect = macho_file.unwind_info_sect_index.?;
    const buffer = macho_file.sections.items(.out)[nsect].items;
    const relocs = macho_file.sections.items(.relocs)[nsect].items;
    const records = self.unwind.records.items;
    const entry_size = @sizeOf(macho.compact_unwind_entry);
    const start = buffer.len - records.len * entry_size;

    for (records, relocs[relocs.len - records.len ..], 0..) |rec, *reloc, i| {
        const offset = start + i * entry_size;
        const entry: macho.compact_unwind_entry = .{
            .rangeStart = rec.getAtomAddress(macho_file),
            .rangeLength = rec.length,
            .compactUnwindEncoding = rec.enc.enc,
            .personalityFunction = 0,
            .lsda = 0,
        };
        @memcpy(buffer[offset..][0..entry_size], mem.asBytes(&entry));
        reloc.* = .{
            .r_address = std.math.cast(i32, offset) orelse return error.Overflow,
            .r_symbolnum = rec.getAtom(macho_file).out_n_sect + 1,
            .r_pcrel = 0,
            .r_length = 3,
            .r_extern = 0,
            .r_type = switch (macho_file.getTarget().cpu.arch) {
                .aarch64 => @backingInt(macho.reloc_type_arm64.ARM64_RELOC_UNSIGNED),
                .x86_64 => @backingInt(macho.reloc_type_x86_64.X86_64_RELOC_UNSIGNED),
                else => unreachable,
            },
        };
    }
}

pub fn hasUnwindRecords(self: *const ZigObject) bool {
    return self.unwind.records.items.len > 0;
}

pub fn hasEhFrameRecords(self: *const ZigObject) bool {
    return self.unwind.frames.items.len > 0;
}

pub fn getAtomRelocs(self: *ZigObject, atom: Atom, macho_file: *MachO) []const Relocation {
    const extra = atom.getExtra(macho_file);
    const relocs = self.relocs.items[extra.rel_index];
    return relocs.items[0..extra.rel_count];
}

pub fn freeAtomRelocs(self: *ZigObject, atom: Atom, macho_file: *MachO) void {
    const extra = atom.getExtra(macho_file);
    self.relocs.items[extra.rel_index].clearRetainingCapacity();
}

pub fn resolveSymbols(self: *ZigObject, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = macho_file.base.comp.gpa;

    for (self.symtab.items(.nlist), self.symtab.items(.atom), self.globals.items, 0..) |nlist, atom_index, *global, i| {
        if (!nlist.n_type.bits.ext) continue;
        if (nlist.n_type.bits.type == .sect) {
            const atom = self.getAtom(atom_index).?;
            if (!atom.isAlive()) continue;
        }

        const gop = try macho_file.resolver.getOrPut(gpa, .{
            .index = @intCast(i),
            .file = self.index,
        }, macho_file);
        if (!gop.found_existing) {
            gop.ref.* = .{ .index = 0, .file = 0 };
        }
        global.* = gop.index;

        if (nlist.n_type.bits.type == .undf and !nlist.tentative()) continue;
        if (gop.ref.getFile(macho_file) == null) {
            gop.ref.* = .{ .index = @intCast(i), .file = self.index };
            continue;
        }

        if (self.asFile().getSymbolRank(.{
            .archive = false,
            .weak = nlist.n_desc.weak_def_or_ref_to_weak,
            .tentative = nlist.tentative(),
        }) < gop.ref.getSymbol(macho_file).?.getSymbolRank(macho_file)) {
            gop.ref.* = .{ .index = @intCast(i), .file = self.index };
        }
    }
}

pub fn markLive(self: *ZigObject, macho_file: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    for (0..self.symbols.items.len) |i| {
        const nlist = self.symtab.items(.nlist)[i];
        if (!nlist.n_type.bits.ext) continue;

        const ref = self.getSymbolRef(@intCast(i), macho_file);
        const file = ref.getFile(macho_file) orelse continue;
        const sym = ref.getSymbol(macho_file).?;
        const should_keep = nlist.n_type.bits.type == .undf or (nlist.tentative() and !sym.flags.tentative);
        if (should_keep and file == .object and !file.object.alive) {
            file.object.alive = true;
            file.object.markLive(macho_file);
        }
    }
}

pub fn mergeSymbolVisibility(self: *ZigObject, macho_file: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.symbols.items, 0..) |sym, i| {
        const ref = self.getSymbolRef(@intCast(i), macho_file);
        const global = ref.getSymbol(macho_file) orelse continue;
        if (sym.visibility.rank() < global.visibility.rank()) {
            global.visibility = sym.visibility;
        }
        if (sym.flags.weak_ref) {
            global.flags.weak_ref = true;
        } else {
            const nlist = self.symtab.items(.nlist)[sym.nlist_idx];
            if (nlist.n_type.bits.ext and nlist.n_type.bits.type == .undf) global.flags.strong_ref = true;
        }
    }
}

pub fn resolveLiterals(self: *ZigObject, lp: *MachO.LiteralPool, macho_file: *MachO) !void {
    _ = self;
    _ = lp;
    _ = macho_file;
    // TODO
}

pub fn dedupLiterals(self: *ZigObject, lp: MachO.LiteralPool, macho_file: *MachO) void {
    _ = self;
    _ = lp;
    _ = macho_file;
    // TODO
}

/// This is just a temporary helper function that allows us to re-read what we wrote to file into a buffer.
/// We need this so that we can write to an archive.
/// TODO implement writing ZigObject data directly to a buffer instead.
pub fn readFileContents(self: *ZigObject, macho_file: *MachO) !void {
    const comp = macho_file.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;
    const diags = &comp.link_diags;
    // Size of the output object file is always the offset + size of the strtab
    const size = macho_file.symtab_cmd.stroff + macho_file.symtab_cmd.strsize;
    try self.data.resize(gpa, size);
    const amt = macho_file.base.file.?.readPositionalAll(io, self.data.items, 0) catch |err|
        return diags.fail("failed to read output file: {s}", .{@errorName(err)});
    if (amt != size)
        return diags.fail("unexpected EOF reading from output file", .{});
}

pub fn updateArSymtab(self: ZigObject, ar_symtab: *Archive.ArSymtab, macho_file: *MachO) error{OutOfMemory}!void {
    const gpa = macho_file.base.comp.gpa;
    for (self.symbols.items, 0..) |sym, i| {
        const ref = self.getSymbolRef(@intCast(i), macho_file);
        const file = ref.getFile(macho_file).?;
        assert(file.getIndex() == self.index);
        if (!sym.flags.@"export") continue;
        const off = try ar_symtab.strtab.insert(gpa, sym.getName(macho_file));
        try ar_symtab.entries.append(gpa, .{ .off = off, .file = self.index });
    }
}

pub fn updateArSize(self: *ZigObject) void {
    self.output_ar_state.size = self.data.items.len;
}

pub fn writeAr(self: ZigObject, writer: anytype) !void {
    // Header
    const size = std.math.cast(usize, self.output_ar_state.size) orelse return error.Overflow;
    try Archive.writeHeader(self.basename, size, writer);
    // Data
    try writer.writeAll(self.data.items);
}

pub fn claimUnresolved(self: *ZigObject, macho_file: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.symbols.items, 0..) |*sym, i| {
        const nlist = self.symtab.items(.nlist)[i];
        if (!nlist.n_type.bits.ext) continue;
        if (nlist.n_type.bits.type != .undf) continue;

        if (self.getSymbolRef(@intCast(i), macho_file).getFile(macho_file) != null) continue;

        const is_import = switch (macho_file.undefined_treatment) {
            .@"error" => false,
            .warn, .suppress => nlist.weakRef(),
            .dynamic_lookup => true,
        };
        if (is_import) {
            sym.value = 0;
            sym.atom_ref = .{ .index = 0, .file = 0 };
            sym.flags.weak = false;
            sym.flags.weak_ref = nlist.weakRef();
            sym.flags.import = is_import;
            sym.visibility = .global;

            const idx = self.globals.items[i];
            macho_file.resolver.values.items[idx - 1] = .{ .index = @intCast(i), .file = self.index };
        }
    }
}

pub fn scanRelocs(self: *ZigObject, macho_file: *MachO) !void {
    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        const sect = atom.getInputSection(macho_file);
        if (sect.isZerofill()) continue;
        try atom.scanRelocs(macho_file);
    }
}

pub fn resolveRelocs(self: *ZigObject, macho_file: *MachO) !void {
    const gpa = macho_file.base.comp.gpa;
    const diags = &macho_file.base.comp.link_diags;

    var has_error = false;
    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        const sect = &macho_file.sections.items(.header)[atom.out_n_sect];
        if (sect.isZerofill()) continue;
        if (!macho_file.isZigSection(atom.out_n_sect)) continue; // Non-Zig sections are handled separately
        if (atom.getRelocs(macho_file).len == 0) continue;
        // TODO: we will resolve and write ZigObject's TLS data twice:
        // once here, and once in writeAtoms
        const atom_size = try macho_file.cast(usize, atom.size);
        const code = try gpa.alloc(u8, atom_size);
        defer gpa.free(code);
        self.getAtomData(macho_file, atom.*, code) catch |err| {
            switch (err) {
                error.InputOutput => return diags.fail("fetching code for '{s}' failed", .{
                    atom.getName(macho_file),
                }),
                else => |e| return diags.fail("failed to fetch code for '{s}': {s}", .{
                    atom.getName(macho_file), @errorName(e),
                }),
            }
            has_error = true;
            continue;
        };
        const file_offset = sect.offset + atom.value;
        atom.resolveRelocs(macho_file, code) catch |err| {
            switch (err) {
                error.ResolveFailed => {},
                else => |e| return diags.fail("failed to resolve relocations: {s}", .{@errorName(e)}),
            }
            has_error = true;
            continue;
        };
        try macho_file.pwriteAll(code, file_offset);
    }

    if (has_error) return error.ResolveFailed;
}

pub fn calcNumRelocs(self: *ZigObject, macho_file: *MachO) void {
    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        const header = &macho_file.sections.items(.header)[atom.out_n_sect];
        if (header.isZerofill()) continue;
        if (!macho_file.isZigSection(atom.out_n_sect) and !macho_file.isDebugSection(atom.out_n_sect)) continue;
        const nreloc = atom.calcNumRelocs(macho_file);
        atom.addExtra(.{ .rel_out_index = header.nreloc, .rel_out_count = nreloc }, macho_file);
        header.nreloc += nreloc;
    }
    if (self.dwarf) |*dwarf| for (Dwarf.macho_sections) |index| {
        const header = &macho_file.sections.items(.header)[dwarf.getSectionIndex(index)];
        header.nreloc = dwarf.countAddresses(index);
    };
}

pub fn writeRelocs(self: *ZigObject, macho_file: *MachO) error{ AlreadyReported, OutOfMemory }!void {
    const gpa = macho_file.base.comp.gpa;
    const diags = &macho_file.base.comp.link_diags;

    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        const header = macho_file.sections.items(.header)[atom.out_n_sect];
        const relocs = macho_file.sections.items(.relocs)[atom.out_n_sect].items;
        if (header.isZerofill()) continue;
        if (!macho_file.isZigSection(atom.out_n_sect) and !macho_file.isDebugSection(atom.out_n_sect)) continue;
        if (atom.getRelocs(macho_file).len == 0) continue;
        const extra = atom.getExtra(macho_file);
        const atom_size = try macho_file.cast(usize, atom.size);
        const code = try gpa.alloc(u8, atom_size);
        defer gpa.free(code);
        self.getAtomData(macho_file, atom.*, code) catch |err|
            return diags.fail("failed to fetch code for '{s}': {s}", .{ atom.getName(macho_file), @errorName(err) });
        const file_offset = header.offset + atom.value;
        try atom.writeRelocs(macho_file, code, relocs[extra.rel_out_index..][0..extra.rel_out_count]);
        try macho_file.pwriteAll(code, file_offset);
    }

    if (self.dwarf) |*dwarf| for (Dwarf.macho_sections) |index| {
        self.writeDebugSectionRelocs(macho_file, dwarf, index) catch |err|
            return diags.fail("failed to write relocations of {t}: {t}", .{ index, err });
    };
}

/// Offsets into other debug sections are final, since linkers do not merge these sections. Addresses
/// are those within this file, with a relocation relative to the section, as other compilers do it:
/// debuggers read the debug information from here without applying relocations.
fn writeDebugSectionRelocs(
    self: *ZigObject,
    macho_file: *MachO,
    dwarf: *Dwarf,
    index: Dwarf.Section.Index,
) !void {
    const Context = struct {
        macho_file: *MachO,
        zo: *ZigObject,
        relocs: []macho.relocation_info,
        count: usize = 0,

        pub fn address(ctx: *@This(), fixup: Dwarf.Fixup) error{MissingSymbol}!u64 {
            const target = fixup.target.symbol;
            const ref = ctx.zo.getSymbolRef(@backingInt(target.id), ctx.macho_file);
            const sym = ref.getSymbol(ctx.macho_file) orelse return error.MissingSymbol;
            const is_import = sym.flags.import;
            const symbolnum: u32 = if (is_import)
                sym.getOutputSymtabIndex(ctx.macho_file) orelse return error.MissingSymbol
            else
                @as(u32, sym.getOutputSectionIndex(ctx.macho_file)) + 1;

            ctx.relocs[ctx.count] = .{
                .r_address = @intCast(fixup.off),
                .r_symbolnum = @intCast(symbolnum),
                .r_pcrel = 0,
                .r_length = 3,
                .r_extern = @intFromBool(is_import),
                .r_type = switch (ctx.macho_file.getTarget().cpu.arch) {
                    .aarch64 => @backingInt(macho.reloc_type_arm64.ARM64_RELOC_UNSIGNED),
                    .x86_64 => @backingInt(macho.reloc_type_x86_64.X86_64_RELOC_UNSIGNED),
                    else => unreachable,
                },
            };
            ctx.count += 1;
            if (is_import) return target.addend;
            return sym.getAddress(.{ .stubs = false }, ctx.macho_file) +% target.addend;
        }
    };

    const io = macho_file.base.comp.io;
    const n_sect = dwarf.getSectionIndex(index);
    const header = macho_file.sections.items(.header)[n_sect];
    // `writeSections` made space for the contents, and writes them once more.
    const contents = macho_file.sections.items(.out)[n_sect].items;
    const amt = try macho_file.base.file.?.readPositionalAll(io, contents, header.offset);
    @memset(contents[amt..], 0);

    var context: Context = .{
        .macho_file = macho_file,
        .zo = self,
        .relocs = macho_file.sections.items(.relocs)[n_sect].items,
    };
    try dwarf.applyFixups(index, contents, &context);
    assert(context.count == header.nreloc);
}

// TODO we need this because not everything gets written out incrementally.
// For example, TLS data gets written out via traditional route.
// Is there any better way of handling this?
pub fn writeAtomsRelocatable(self: *ZigObject, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        const sect = atom.getInputSection(macho_file);
        if (sect.isZerofill()) continue;
        if (macho_file.isZigSection(atom.out_n_sect)) continue;
        const off = try macho_file.cast(usize, atom.value);
        const size = try macho_file.cast(usize, atom.size);
        const buffer = macho_file.sections.items(.out)[atom.out_n_sect].items;
        try self.getAtomData(macho_file, atom.*, buffer[off..][0..size]);
        if (atom.getRelocs(macho_file).len == 0) continue;
        const relocs = macho_file.sections.items(.relocs)[atom.out_n_sect].items;
        const extra = atom.getExtra(macho_file);
        try atom.writeRelocs(macho_file, buffer[off..][0..size], relocs[extra.rel_out_index..][0..extra.rel_out_count]);
    }
}

// TODO we need this because not everything gets written out incrementally.
// For example, TLS data gets written out via traditional route.
// Is there any better way of handling this?
pub fn writeAtoms(self: *ZigObject, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.getAtoms()) |atom_index| {
        const atom = self.getAtom(atom_index) orelse continue;
        if (!atom.isAlive()) continue;
        const sect = atom.getInputSection(macho_file);
        if (sect.isZerofill()) continue;
        if (macho_file.isZigSection(atom.out_n_sect)) continue;
        const off = try macho_file.cast(usize, atom.value);
        const size = try macho_file.cast(usize, atom.size);
        const buffer = macho_file.sections.items(.out)[atom.out_n_sect].items;
        try self.getAtomData(macho_file, atom.*, buffer[off..][0..size]);
        try atom.resolveRelocs(macho_file, buffer[off..][0..size]);
    }
}

pub fn calcSymtabSize(self: *ZigObject, macho_file: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.symbols.items, 0..) |*sym, i| {
        const ref = self.getSymbolRef(@intCast(i), macho_file);
        const file = ref.getFile(macho_file) orelse continue;
        if (file.getIndex() != self.index) continue;
        if (sym.getAtom(macho_file)) |atom| if (!atom.isAlive()) continue;
        if (macho_file.discard_local_symbols and sym.isLocal()) continue;
        const name = sym.getName(macho_file);
        assert(name.len > 0);
        sym.flags.output_symtab = true;
        if (sym.isLocal()) {
            sym.addExtra(.{ .symtab = self.output_symtab_ctx.nlocals }, macho_file);
            self.output_symtab_ctx.nlocals += 1;
        } else if (sym.flags.@"export") {
            sym.addExtra(.{ .symtab = self.output_symtab_ctx.nexports }, macho_file);
            self.output_symtab_ctx.nexports += 1;
        } else {
            assert(sym.flags.import);
            sym.addExtra(.{ .symtab = self.output_symtab_ctx.nimports }, macho_file);
            self.output_symtab_ctx.nimports += 1;
        }
        self.output_symtab_ctx.strsize += @as(u32, @intCast(name.len + 1));
    }
}

pub fn writeSymtab(self: ZigObject, macho_file: *MachO, ctx: anytype) void {
    const tracy = trace(@src());
    defer tracy.end();

    var n_strx = self.output_symtab_ctx.stroff;
    for (self.symbols.items, 0..) |sym, i| {
        const ref = self.getSymbolRef(@intCast(i), macho_file);
        const file = ref.getFile(macho_file) orelse continue;
        if (file.getIndex() != self.index) continue;
        const idx = sym.getOutputSymtabIndex(macho_file) orelse continue;
        const out_sym = &ctx.symtab.items[idx];
        out_sym.n_strx = n_strx;
        sym.setOutputSym(macho_file, out_sym);
        const name = sym.getName(macho_file);
        @memcpy(ctx.strtab.items[n_strx..][0..name.len], name);
        n_strx += @intCast(name.len);
        ctx.strtab.items[n_strx] = 0;
        n_strx += 1;
    }
}

pub fn getInputSection(self: ZigObject, atom: Atom, macho_file: *MachO) macho.section_64 {
    _ = self;
    var sect = macho_file.sections.items(.header)[atom.out_n_sect];
    sect.addr = 0;
    sect.offset = 0;
    sect.size = atom.size;
    sect.@"align" = atom.alignment.toLog2Units();
    return sect;
}

pub fn flush(self: *ZigObject, macho_file: *MachO, tid: Zcu.PerThread.Id) link.Error!void {
    const diags = &macho_file.base.comp.link_diags;

    // Handle any lazy symbols that were emitted by incremental compilation.
    if (self.lazy_syms.getPtr(.anyerror_type)) |metadata| {
        const active = macho_file.base.comp.zcu.?.activate(tid);
        defer active.deactivate();

        // Most lazy symbols can be updated on first use, but
        // anyerror needs to wait for everything to be flushed.
        if (metadata.text_state != .unused) self.updateLazySymbol(
            macho_file,
            active.pt,
            .{ .kind = .code, .ty = .anyerror_type },
            metadata.text_symbol_index,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.AlreadyReported => |e| return e,
            else => |e| return diags.fail("failed to update lazy symbol: {s}", .{@errorName(e)}),
        };
        if (metadata.const_state != .unused) self.updateLazySymbol(
            macho_file,
            active.pt,
            .{ .kind = .const_data, .ty = .anyerror_type },
            metadata.const_symbol_index,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.AlreadyReported => |e| return e,
            else => |e| return diags.fail("failed to update lazy symbol: {s}", .{@errorName(e)}),
        };
    }
    for (self.lazy_syms.values()) |*metadata| {
        if (metadata.text_state != .unused) metadata.text_state = .flushed;
        if (metadata.const_state != .unused) metadata.const_state = .flushed;
    }

    if (self.dwarf) |*dwarf| {
        const active = macho_file.base.comp.zcu.?.activate(tid);
        defer active.deactivate();
        dwarf.flush(active.pt) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => |e| return diags.fail("failed to flush dwarf module: {s}", .{@errorName(e)}),
        };

        self.debug_abbrev_dirty = false;
        self.debug_aranges_dirty = false;
        self.debug_strtab_dirty = false;
    }

    // The point of flush() is to commit changes, so in theory, nothing should
    // be dirty after this. However, it is possible for some things to remain
    // dirty because they fail to be written in the event of compile errors,
    // such as debug_line_header_dirty and debug_info_header_dirty.
    assert(!self.debug_abbrev_dirty);
    assert(!self.debug_aranges_dirty);
    assert(!self.debug_strtab_dirty);
}

pub fn navSymbol(
    zo: *ZigObject,
    macho_file: *MachO,
    nav_index: InternPool.Nav.Index,
) link.Error!link.File.SymbolId {
    const zcu = macho_file.base.comp.zcu.?;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    if (nav.getExtern(ip)) |@"extern"| {
        const sym_index = try zo.getGlobalSymbol(
            macho_file,
            nav.name.toSlice(ip),
            @"extern".lib_name.toSlice(ip),
        );
        if (@"extern".linkage == .weak) zo.markWeakImport(sym_index);
        if (nav.resolved.?.@"threadlocal") {
            zo.symbols.items[sym_index].flags.tlv = true;
        }
        return @fromBackingInt(sym_index);
    } else {
        return @fromBackingInt(try zo.getOrCreateMetadataForNav(macho_file, nav_index));
    }
}

/// The program runs without a definition of the symbol; its address is null then.
fn markWeakImport(zo: *ZigObject, sym_index: Symbol.Index) void {
    const sym = &zo.symbols.items[sym_index];
    const nlist = &zo.symtab.items(.nlist)[sym.nlist_idx];
    if (nlist.n_type.bits.type != .undf) return; // Exported by this module.
    sym.flags.weak_ref = true;
    nlist.n_desc.weak_ref = true;
}

pub fn relocSymAddr(
    self: *ZigObject,
    macho_file: *MachO,
    reloc_info: link.File.RelocInfo,
) !void {
    const sym_index = @backingInt(reloc_info.target);
    const sym = self.symbols.items[sym_index];
    switch (reloc_info.parent) {
        .none => unreachable,
        .atom_index => |atom_index| {
            const parent_atom = self.symbols.items[@backingInt(atom_index)].getAtom(macho_file).?;
            try parent_atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = @intCast(reloc_info.offset),
                .target = sym_index,
                .addend = reloc_info.addend,
                .type = .unsigned,
                .meta = .{
                    .pcrel = false,
                    .has_subtractor = false,
                    .length = 3,
                    .symbolnum = @intCast(sym.nlist_idx),
                },
            });
        },
        .debug_output => |debug_output| try debug_output.dwarf.infoExternalReloc(.{
            .source_off = @intCast(reloc_info.offset),
            .target_sym = @fromBackingInt(@intCast(sym_index)),
            .target_off = @bitCast(reloc_info.addend),
        }),
    }
}

pub fn uavSymbol(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    uav: InternPool.Index,
    explicit_alignment: Atom.Alignment,
) !link.File.SymbolId {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const val = Value.fromInterned(uav);
    const uav_alignment = switch (explicit_alignment) {
        .none => val.typeOf(zcu).abiAlignment(zcu),
        else => explicit_alignment,
    };
    if (self.uavs.get(uav)) |metadata| {
        const sym = self.symbols.items[metadata.symbol_index];
        const existing_alignment = sym.getAtom(macho_file).?.alignment;
        if (uav_alignment.order(existing_alignment).compare(.lte))
            return @fromBackingInt(@intCast(metadata.symbol_index));
    }

    var name_buf: [32]u8 = undefined;
    const name = std.mem.print(&name_buf, "__anon_{d}", .{
        @backingInt(uav),
    }) catch unreachable;
    const sym_index = self.lowerConst(
        macho_file,
        pt,
        name,
        val,
        uav_alignment,
        macho_file.zig_const_sect_index.?,
    ) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| return macho_file.base.comp.link_diags.fail(
            "failed to lower constant value: {t}",
            .{e},
        ),
    };
    try self.uavs.put(gpa, uav, .{ .symbol_index = @backingInt(sym_index) });
    return sym_index;
}

fn freeNavMetadata(self: *ZigObject, macho_file: *MachO, sym_index: Symbol.Index) void {
    const sym = self.symbols.items[sym_index];
    sym.getAtom(macho_file).?.free(macho_file);
    log.debug("adding %{d} to local symbols free list", .{sym_index});
    // TODO redo this
    // TODO free GOT entry here
}

pub fn freeNav(self: *ZigObject, macho_file: *MachO, nav_index: InternPool.Nav.Index) void {
    const gpa = macho_file.base.comp.gpa;
    log.debug("freeNav 0x{x}", .{nav_index});

    if (self.navs.fetchRemove(nav_index)) |const_kv| {
        var kv = const_kv;
        const sym_index = kv.value.symbol_index;
        self.freeNavMetadata(macho_file, sym_index);
        kv.value.exports.deinit(gpa);
    }

    // TODO free decl in dSYM
}

pub fn updateFunc(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) link.Error!void {
    const tracy = trace(@src());
    defer tracy.end();

    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const func = zcu.funcInfo(func_index);

    const sym_index = try self.getOrCreateMetadataForNav(macho_file, func.owner_nav);
    self.symbols.items[sym_index].getAtom(macho_file).?.freeRelocs(macho_file);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var debug_wip_nav = if (self.dwarf) |*dwarf| try dwarf.initWipNav(pt, func.owner_nav, @fromBackingInt(@intCast(sym_index))) else null;
    defer if (debug_wip_nav) |*wip_nav| wip_nav.deinit();

    codegen.emitFunction(
        &macho_file.base,
        pt,
        func_index,
        @fromBackingInt(@intCast(sym_index)),
        mir,
        &aw.writer,
        if (debug_wip_nav) |*wip_nav| .{ .dwarf = wip_nav } else .none,
    ) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const code = aw.written();

    const sect_index = try self.getNavOutputSection(macho_file, zcu, func.owner_nav, sym_index, code);
    try self.updateNavCode(macho_file, pt, func.owner_nav, sym_index, sect_index, code);
    if (debug_wip_nav) |*wip_nav| self.dwarf.?.finishWipNavFunc(pt, func.owner_nav, code.len, wip_nav) catch |err|
        return macho_file.base.cgFail(func.owner_nav, "falied to finish dwarf function: {s}", .{@errorName(err)});

    // Exports will be updated by `Zcu.processExports` after the update.
    // When the function moved, `flush` resolves the relocations of its callers anew.
}

pub fn updateNav(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    nav_index: InternPool.Nav.Index,
) link.Error!void {
    const tracy = trace(@src());
    defer tracy.end();

    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);

    switch (ip.indexToKey(nav.resolved.?.value)) {
        else => {},
        .@"extern" => |@"extern"| {
            // Extern variable gets a __got entry only
            const name = @"extern".name.toSlice(ip);
            const lib_name = @"extern".lib_name.toSlice(ip);
            const sym_index = try self.getGlobalSymbol(macho_file, name, lib_name);
            if (@"extern".linkage == .weak) self.markWeakImport(sym_index);
            if (nav.resolved.?.@"threadlocal" and macho_file.base.comp.config.any_non_single_threaded) self.symbols.items[sym_index].flags.tlv = true;
            if (self.dwarf) |*dwarf| {
                var debug_wip_nav = try dwarf.initWipNav(pt, nav_index, @fromBackingInt(@intCast(sym_index)));
                defer debug_wip_nav.deinit();
                dwarf.finishWipNav(pt, nav_index, &debug_wip_nav) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled, error.AlreadyReported => |e| return e,
                    else => |e| return macho_file.base.cgFail(nav_index, "failed to finish dwarf nav: {s}", .{@errorName(e)}),
                };
            }
            return;
        },
    }

    if (Type.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu)) {
        const sym_index = try self.getOrCreateMetadataForNav(macho_file, nav_index);
        self.symbols.items[sym_index].getAtom(macho_file).?.freeRelocs(macho_file);

        var aw: std.Io.Writer.Allocating = .init(zcu.gpa);
        defer aw.deinit();

        var debug_wip_nav = if (self.dwarf) |*dwarf| try dwarf.initWipNav(pt, nav_index, @fromBackingInt(@intCast(sym_index))) else null;
        defer if (debug_wip_nav) |*wip_nav| wip_nav.deinit();

        codegen.generateSymbol(
            &macho_file.base,
            pt,
            .fromInterned(nav.resolved.?.value),
            &aw.writer,
            .{ .atom_index = @fromBackingInt(@intCast(sym_index)) },
        ) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        const code = aw.written();

        const sect_index = try self.getNavOutputSection(macho_file, zcu, nav_index, sym_index, code);
        if (isThreadlocal(macho_file, nav_index))
            try self.updateTlv(macho_file, zcu, nav_index, sym_index, sect_index, code)
        else
            try self.updateNavCode(macho_file, pt, nav_index, sym_index, sect_index, code);

        if (debug_wip_nav) |*wip_nav| self.dwarf.?.finishWipNav(pt, nav_index, wip_nav) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.AlreadyReported => |e| return e,
            else => |e| return macho_file.base.cgFail(nav_index, "failed to finish dwarf nav: {s}", .{@errorName(e)}),
        };
    } else if (self.dwarf) |*dwarf| try dwarf.updateComptimeNav(pt, nav_index);

    // Exports will be updated by `Zcu.processExports` after the update.
}

fn updateNavCode(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    nav_index: InternPool.Nav.Index,
    sym_index: Symbol.Index,
    sect_index: u8,
    code: []const u8,
) link.Error!void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const comp = zcu.comp;
    const io = comp.io;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);

    log.debug("updateNavCode {f} 0x{x}", .{ nav.fqn.fmt(ip), nav_index });

    const mod = zcu.navFileScope(nav_index).mod.?;
    const target = &mod.resolved_target.result;
    const required_alignment = switch (nav.resolved.?.@"align") {
        .none => switch (mod.optimize_mode) {
            .debug, .safe, .fast => target_util.defaultFunctionAlignment(target),
            .small => target_util.minFunctionAlignment(target),
        }.maxStrict(Type.fromInterned(nav.resolved.?.type).abiAlignment(zcu)),
        else => |a| a.maxStrict(target_util.minFunctionAlignment(target)),
    };

    const sect = &macho_file.sections.items(.header)[sect_index];
    const sym = &self.symbols.items[sym_index];
    const nlist = &self.symtab.items(.nlist)[sym.nlist_idx];
    const atom = sym.getAtom(macho_file).?;

    sym.out_n_sect = sect_index;
    atom.out_n_sect = sect_index;

    const sym_name = try gpa.printSentinel("_{s}", .{nav.fqn.toSlice(ip)}, 0);
    defer gpa.free(sym_name);
    sym.name = try self.addString(gpa, sym_name);
    atom.setAlive(true);
    atom.name = sym.name;
    nlist.n_strx = sym.name.pos;
    nlist.n_type = .{ .bits = .{ .ext = false, .type = .sect, .pext = false, .is_stab = 0 } };
    nlist.n_sect = sect_index + 1;
    self.symtab.items(.size)[sym.nlist_idx] = code.len;

    if (!macho_file.isZigSection(sect_index)) {
        // `flush` places this one together with the atoms of other objects. Variables keep their
        // natural alignment: some sections are arrays for others, such as `__mod_init_func`.
        atom.alignment = if (ip.isFunctionType(nav.resolved.?.type))
            required_alignment
        else
            zcu.navAlignment(nav_index);
        atom.size = code.len;
        sym.value = 0;
        nlist.n_value = 0;
        return self.setAtomContents(gpa, atom.atom_index, sym_index, code);
    }

    const old_size = atom.size;
    const old_vaddr = atom.value;
    atom.alignment = required_alignment;
    atom.size = code.len;

    if (old_size > 0) {
        const capacity = atom.capacity(macho_file);
        const need_realloc = code.len > capacity or !required_alignment.check(atom.value);

        if (need_realloc) {
            atom.grow(macho_file) catch |err|
                return macho_file.base.cgFail(nav_index, "failed to grow atom: {s}", .{@errorName(err)});
            log.debug("growing {f} from 0x{x} to 0x{x}", .{ nav.fqn.fmt(ip), old_vaddr, atom.value });
            if (old_vaddr != atom.value) {
                sym.value = 0;
                nlist.n_value = 0;
            }
        } else if (code.len < old_size) {
            atom.shrink(macho_file);
        } else if (self.getAtom(atom.next_index) == null) {
            atom.grow(macho_file) catch |err|
                return macho_file.base.cgFail(nav_index, "failed to grow atom: {s}", .{@errorName(err)});
        }
    } else {
        atom.allocate(macho_file) catch |err|
            return macho_file.base.cgFail(nav_index, "failed to allocate atom: {s}", .{@errorName(err)});
        errdefer self.freeNavMetadata(macho_file, sym_index);

        sym.value = 0;
        nlist.n_value = 0;
    }

    if (!sect.isZerofill()) {
        const file_offset = sect.offset + atom.value;
        macho_file.base.file.?.writePositionalAll(io, code, file_offset) catch |err|
            return macho_file.base.cgFail(nav_index, "failed to write output file: {t}", .{err});
    }
}

fn setAtomContents(
    self: *ZigObject,
    gpa: Allocator,
    atom_index: Atom.Index,
    sym_index: Symbol.Index,
    code: []const u8,
) error{OutOfMemory}!void {
    const data = try gpa.dupe(u8, code);
    errdefer gpa.free(data);
    const gop = try self.atom_contents.getOrPut(gpa, atom_index);
    if (gop.found_existing) gop.value_ptr.deinit(gpa);
    gop.value_ptr.* = .{ .symbol_index = sym_index, .data = data };
}

/// Lowering a TLV on macOS involves two stages:
/// 1. first we lower the initializer into appopriate section (__thread_data or __thread_bss)
/// 2. next, we create a corresponding threadlocal variable descriptor in __thread_vars
fn updateTlv(
    self: *ZigObject,
    macho_file: *MachO,
    zcu: *Zcu,
    nav_index: InternPool.Nav.Index,
    sym_index: Symbol.Index,
    sect_index: u8,
    code: []const u8,
) !void {
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);

    log.debug("updateTlv {f} (0x{x})", .{ nav.fqn.fmt(ip), nav_index });

    // 1. Lower TLV initializer
    const init_sym_index = try self.createTlvInitializer(
        macho_file,
        nav.fqn.toSlice(ip),
        zcu.navAlignment(nav_index),
        sect_index,
        code,
    );

    // The relocations of the value belong to the initializer. The descriptor gets its own.
    {
        const init_atom = self.symbols.items[init_sym_index].getAtom(macho_file).?;
        const atom = self.symbols.items[sym_index].getAtom(macho_file).?;
        var init_extra = init_atom.getExtra(macho_file);
        var extra = atom.getExtra(macho_file);
        mem.swap(u32, &init_extra.rel_index, &extra.rel_index);
        mem.swap(u32, &init_extra.rel_count, &extra.rel_count);
        init_atom.setExtra(init_extra, macho_file);
        atom.setExtra(extra, macho_file);
    }

    // 2. Create TLV descriptor
    try self.createTlvDescriptor(macho_file, sym_index, init_sym_index, nav.fqn.toSlice(ip));
}

fn createTlvInitializer(
    self: *ZigObject,
    macho_file: *MachO,
    name: []const u8,
    alignment: Atom.Alignment,
    sect_index: u8,
    code: []const u8,
) !Symbol.Index {
    const gpa = macho_file.base.comp.gpa;
    const sym_name = try gpa.print("{s}$tlv$init", .{name});
    defer gpa.free(sym_name);
    const string = try self.addString(gpa, sym_name);

    const sym_index = try self.newSymbolWithAtom(gpa, string, macho_file);
    const sym = &self.symbols.items[sym_index];
    const nlist = &self.symtab.items(.nlist)[sym.nlist_idx];
    const atom = sym.getAtom(macho_file).?;
    sym.out_n_sect = sect_index;
    atom.out_n_sect = sect_index;
    atom.setAlive(true);
    atom.alignment = alignment;
    atom.size = code.len;
    nlist.n_sect = sect_index + 1;
    self.symtab.items(.size)[sym.nlist_idx] = code.len;

    const slice = macho_file.sections.slice();
    const header = slice.items(.header)[sect_index];

    // We only store the data for the TLV if it's non-zerofill.
    try self.setAtomContents(
        gpa,
        atom.atom_index,
        sym_index,
        if (header.isZerofill()) &.{} else code,
    );

    return sym_index;
}

fn createTlvDescriptor(
    self: *ZigObject,
    macho_file: *MachO,
    sym_index: Symbol.Index,
    init_sym_index: Symbol.Index,
    name: []const u8,
) !void {
    const gpa = macho_file.base.comp.gpa;

    const sym = &self.symbols.items[sym_index];
    const nlist = &self.symtab.items(.nlist)[sym.nlist_idx];
    const atom = sym.getAtom(macho_file).?;
    const alignment = Atom.Alignment.fromNonzeroByteUnits(@alignOf(u64));
    const size: u64 = @sizeOf(u64) * 3;

    const sect_index = macho_file.getSectionByName("__DATA", "__thread_vars") orelse
        try macho_file.addSection("__DATA", "__thread_vars", .{
            .flags = macho.S_THREAD_LOCAL_VARIABLES,
        });
    sym.out_n_sect = sect_index;
    atom.out_n_sect = sect_index;

    sym.value = 0;
    sym.name = try self.addString(gpa, name);
    atom.setAlive(true);
    atom.name = sym.name;
    nlist.n_strx = sym.name.pos;
    nlist.n_sect = sect_index + 1;
    nlist.n_type = .{ .bits = .{ .ext = false, .type = .sect, .pext = false, .is_stab = 0 } };
    nlist.n_value = 0;
    self.symtab.items(.size)[sym.nlist_idx] = size;

    atom.alignment = alignment;
    atom.size = size;

    const tlv_bootstrap_index = try self.getGlobalSymbol(macho_file, "_tlv_bootstrap", null);
    try atom.addReloc(macho_file, .{
        .tag = .@"extern",
        .offset = 0,
        .target = tlv_bootstrap_index,
        .addend = 0,
        .type = .unsigned,
        .meta = .{
            .pcrel = false,
            .has_subtractor = false,
            .length = 3,
            .symbolnum = @intCast(tlv_bootstrap_index),
        },
    });
    try atom.addReloc(macho_file, .{
        .tag = .@"extern",
        .offset = 16,
        .target = init_sym_index,
        .addend = 0,
        .type = .unsigned,
        .meta = .{
            .pcrel = false,
            .has_subtractor = false,
            .length = 3,
            .symbolnum = @intCast(init_sym_index),
        },
    });
}

fn getNavOutputSection(
    self: *ZigObject,
    macho_file: *MachO,
    zcu: *Zcu,
    nav_index: InternPool.Nav.Index,
    sym_index: Symbol.Index,
    code: []const u8,
) link.Error!u8 {
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    const nav_val: Value = .fromInterned(nav.resolved.?.value);
    if (nav.resolved.?.@"linksection".unwrap()) |section_name|
        return self.getLinksection(macho_file, zcu, nav_index, sym_index, section_name.toSlice(ip));
    if (ip.isFunctionType(nav_val.typeOf(zcu).toIntern())) return macho_file.zig_text_sect_index.?;
    // The bytes of a pointer are 0 until its relocation is applied.
    const is_zero = self.symbols.items[sym_index].getAtom(macho_file).?.getRelocs(macho_file).len == 0 and
        mem.allEqual(u8, code, 0);
    if (nav.resolved.?.@"threadlocal" and macho_file.base.comp.config.any_non_single_threaded) {
        if (is_zero) return macho_file.getSectionByName("__DATA", "__thread_bss") orelse try macho_file.addSection(
            "__DATA",
            "__thread_bss",
            .{ .flags = macho.S_THREAD_LOCAL_ZEROFILL },
        );
        return macho_file.getSectionByName("__DATA", "__thread_data") orelse try macho_file.addSection(
            "__DATA",
            "__thread_data",
            .{ .flags = macho.S_THREAD_LOCAL_REGULAR },
        );
    }
    if (nav.resolved.?.@"const") return macho_file.zig_const_sect_index.?;
    if (nav_val.isUndef(zcu))
        return switch (zcu.navFileScope(nav_index).mod.?.optimize_mode) {
            .debug, .safe => macho_file.zig_data_sect_index.?,
            .fast, .small => macho_file.zig_bss_sect_index.?,
        };
    if (is_zero) return macho_file.zig_bss_sect_index.?;
    return macho_file.zig_data_sect_index.?;
}

fn getLinksection(
    self: *ZigObject,
    macho_file: *MachO,
    zcu: *Zcu,
    nav_index: InternPool.Nav.Index,
    sym_index: Symbol.Index,
    section_name: []const u8,
) link.Error!u8 {
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    const spec = section_spec.parse(section_name) catch |err| switch (err) {
        error.InvalidSectionSpec => return macho_file.base.cgFail(
            nav_index,
            "invalid linksection '{s}': Mach-O sections are given as \"segment,section[,type[,attributes]]\"",
            .{section_name},
        ),
        error.UnsupportedSectionType => return macho_file.base.cgFail(
            nav_index,
            "linksection '{s}': sections of this type are made by the linker",
            .{section_name},
        ),
    };
    if (isThreadlocal(macho_file, nav_index)) return macho_file.base.cgFail(
        nav_index,
        "linksection '{s}': thread-local variables have their own sections on Mach-O",
        .{section_name},
    );

    if (ip.isFunctionType(nav.resolved.?.type)) {
        return macho_file.getSectionByName(spec.segname, spec.sectname) orelse
            try macho_file.addSection(spec.segname, spec.sectname, .{
                .flags = spec.flags | macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
            });
    }

    // dyld does not write to the segment of the code.
    if (mem.eql(u8, spec.segname, "__TEXT") and
        self.symbols.items[sym_index].getAtom(macho_file).?.getRelocs(macho_file).len > 0)
    {
        return macho_file.base.cgFail(
            nav_index,
            "linksection '{s}': a variable with pointers cannot be in a read-only segment",
            .{section_name},
        );
    }

    // The same section as for a variable of a C object.
    return Atom.initOutputSection(.{
        .segname = MachO.makeStaticString(spec.segname),
        .sectname = MachO.makeStaticString(spec.sectname),
        .flags = spec.flags,
    }, macho_file);
}

fn lowerConst(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    name: []const u8,
    val: Value,
    required_alignment: Atom.Alignment,
    output_section_index: u8,
) !link.File.SymbolId {
    const gpa = macho_file.base.comp.gpa;

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const name_str = try self.addString(gpa, name);
    const sym_index = try self.newSymbolWithAtom(gpa, name_str, macho_file);

    codegen.generateSymbol(
        &macho_file.base,
        pt,
        val,
        &aw.writer,
        .{ .atom_index = @fromBackingInt(@intCast(sym_index)) },
    ) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const code = aw.written();

    const sym = &self.symbols.items[sym_index];
    sym.out_n_sect = output_section_index;

    const nlist = &self.symtab.items(.nlist)[sym.nlist_idx];
    nlist.n_sect = output_section_index + 1;
    self.symtab.items(.size)[sym.nlist_idx] = code.len;

    const atom = sym.getAtom(macho_file).?;
    atom.setAlive(true);
    atom.alignment = required_alignment;
    atom.size = code.len;
    atom.out_n_sect = output_section_index;

    try atom.allocate(macho_file);
    // TODO rename and re-audit this method
    errdefer self.freeNavMetadata(macho_file, sym_index);

    const sect = macho_file.sections.items(.header)[output_section_index];
    const file_offset = sect.offset + atom.value;
    try macho_file.pwriteAll(code, file_offset);

    return @fromBackingInt(@intCast(sym_index));
}

pub fn updateExports(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    export_indices: []const Zcu.Export.Index,
) link.Error!void {
    const tracy = trace(@src());
    defer tracy.end();

    const zcu = pt.zcu;
    const gpa = macho_file.base.comp.gpa;

    // Delete all existing exports first
    for (self.navs.values()) |*metadata| {
        for (metadata.exports.items) |nlist_index| {
            const nlist = &self.symtab.items(.nlist)[nlist_index];
            self.symtab.items(.size)[nlist_index] = 0;
            _ = self.globals_lookup.remove(nlist.n_strx);
            // TODO actually remove the export
            // const sym_index = macho_file.globals.get(nlist.n_strx).?;
            // const sym = &self.symbols.items[sym_index];
            // if (sym.file == self.index) {
            //     sym.* = .{};
            // }
            nlist.* = MachO.null_sym;
        }
        metadata.exports.clearRetainingCapacity();
    }
    for (self.uavs.values()) |*metadata| {
        for (metadata.exports.items) |nlist_index| {
            const nlist = &self.symtab.items(.nlist)[nlist_index];
            self.symtab.items(.size)[nlist_index] = 0;
            _ = self.globals_lookup.remove(nlist.n_strx);
            // TODO actually remove the export
            // const sym_index = macho_file.globals.get(nlist.n_strx).?;
            // const sym = &self.symbols.items[sym_index];
            // if (sym.file == self.index) {
            //     sym.* = .{};
            // }
            nlist.* = MachO.null_sym;
        }
        metadata.exports.clearRetainingCapacity();
    }

    for (export_indices) |export_index| {
        const exp = export_index.ptr(zcu);

        const metadata = switch (exp.exported) {
            .nav => |nav| blk: {
                _ = try self.getOrCreateMetadataForNav(macho_file, nav);
                break :blk self.navs.getPtr(nav).?;
            },
            .uav => |uav| self.uavs.getPtr(uav) orelse blk: {
                _ = try self.uavSymbol(macho_file, pt, uav, .none);
                break :blk self.uavs.getPtr(uav).?;
            },
        };
        const sym_index = metadata.symbol_index;
        const nlist_idx = self.symbols.items[sym_index].nlist_idx;
        const nlist = self.symtab.items(.nlist)[nlist_idx];

        if (exp.opts.section.unwrap()) |section_name| {
            if (!section_name.eqlSlice("__text", &zcu.intern_pool)) {
                try zcu.failed_exports.ensureUnusedCapacity(zcu.gpa, 1);
                zcu.failed_exports.putAssumeCapacityNoClobber(export_index, try Zcu.ErrorMsg.create(
                    gpa,
                    exp.src,
                    "Unimplemented: ExportOptions.section",
                    .{},
                ));
                continue;
            }
        }

        const exp_name = exp.opts.name.toSlice(&zcu.intern_pool);
        const global_nlist_index = try self.getGlobalSymbol(macho_file, exp_name, null);
        try metadata.exports.append(gpa, global_nlist_index);

        const global_nlist = &self.symtab.items(.nlist)[global_nlist_index];
        // Of several exports with one name a strong one counts, otherwise the first.
        if (exp.opts.linkage == .weak and global_nlist.n_type.bits.type == .sect) continue;
        const atom_index = self.symtab.items(.atom)[nlist_idx];
        const global_sym = &self.symbols.items[global_nlist_index];
        global_sym.flags.tlv = self.symbols.items[sym_index].flags.tlv;
        global_nlist.n_value = nlist.n_value;
        global_nlist.n_sect = nlist.n_sect;
        global_nlist.n_type = .{ .bits = .{ .ext = true, .type = .sect, .pext = false, .is_stab = 0 } };
        self.symtab.items(.size)[global_nlist_index] = self.symtab.items(.size)[nlist_idx];
        self.symtab.items(.atom)[global_nlist_index] = atom_index;
        global_sym.atom_ref = .{ .index = atom_index, .file = self.index };

        switch (exp.opts.linkage) {
            .strong => {
                global_nlist.n_desc.weak_def_or_ref_to_weak = false;
                global_sym.visibility = .global;
                global_sym.flags.weak = false;
            },
            .weak => {
                // Weak linkage is specified as part of n_desc field.
                // Symbol's n_type is like for a symbol with strong linkage.
                global_nlist.n_desc.weak_def_or_ref_to_weak = true;
                global_sym.visibility = .global;
                global_sym.flags.weak = true;
            },
        }
        switch (exp.opts.visibility) {
            // There is no protected visibility: symbols of an image are never replaced by others
            // here, because of the two-level namespace.
            .default, .protected => {},
            .hidden => {
                global_nlist.n_type.bits.pext = true;
                global_sym.visibility = .hidden;
            },
        }
    }
}

fn updateLazySymbol(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    lazy_sym: link.File.LazySymbol,
    symbol_index: Symbol.Index,
) !void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;

    self.symbols.items[symbol_index].getAtom(macho_file).?.freeRelocs(macho_file);

    var required_alignment: Atom.Alignment = .none;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const name_str = blk: {
        const name = try gpa.print("__lazy_{s}_{f}", .{
            @tagName(lazy_sym.kind),
            Type.fromInterned(lazy_sym.ty).fmt(zcu),
        });
        defer gpa.free(name);
        break :blk try self.addString(gpa, name);
    };

    try codegen.generateLazySymbol(
        &macho_file.base,
        pt,
        lazy_sym,
        &required_alignment,
        &aw.writer,
        .none,
        .{ .atom_index = @fromBackingInt(@intCast(symbol_index)) },
    );
    const code = aw.written();

    const output_section_index = switch (lazy_sym.kind) {
        .code => macho_file.zig_text_sect_index.?,
        .const_data => macho_file.zig_const_sect_index.?,
    };
    const sym = &self.symbols.items[symbol_index];
    sym.name = name_str;
    sym.out_n_sect = output_section_index;

    const nlist = &self.symtab.items(.nlist)[sym.nlist_idx];
    nlist.n_strx = name_str.pos;
    nlist.n_type = .{ .bits = .{ .ext = false, .type = .sect, .pext = false, .is_stab = 0 } };
    nlist.n_sect = output_section_index + 1;
    self.symtab.items(.size)[sym.nlist_idx] = code.len;

    const atom = sym.getAtom(macho_file).?;
    atom.setAlive(true);
    atom.name = name_str;
    atom.alignment = required_alignment;
    atom.size = code.len;
    atom.out_n_sect = output_section_index;

    try atom.allocate(macho_file);
    errdefer self.freeNavMetadata(macho_file, symbol_index);

    sym.value = 0;
    nlist.n_value = 0;

    const sect = macho_file.sections.items(.header)[output_section_index];
    const file_offset = sect.offset + atom.value;
    try macho_file.pwriteAll(code, file_offset);
}

pub fn updateLineNumber(self: *ZigObject, pt: Zcu.PerThread, ti_id: InternPool.TrackedInst.Index, line: u32) link.Error!void {
    if (self.dwarf) |*dwarf| {
        const comp = dwarf.bin_file.comp;
        const diags = &comp.link_diags;
        dwarf.updateLineNumber(pt.zcu, ti_id, line) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.AlreadyReported => |e| return e,
            else => |e| return diags.fail("failed to update dwarf line numbers: {s}", .{@errorName(e)}),
        };
    }
}

pub fn getGlobalSymbol(self: *ZigObject, macho_file: *MachO, name: []const u8, lib_name: ?[]const u8) !u32 {
    _ = lib_name;
    const gpa = macho_file.base.comp.gpa;
    const sym_name = try gpa.print("_{s}", .{name});
    defer gpa.free(sym_name);
    const name_str = try self.addString(gpa, sym_name);
    const lookup_gop = try self.globals_lookup.getOrPut(gpa, name_str.pos);
    if (!lookup_gop.found_existing) {
        const sym_index = try self.newSymbol(gpa, name_str, .{});
        const sym = &self.symbols.items[sym_index];
        lookup_gop.value_ptr.* = sym.nlist_idx;
    }
    return lookup_gop.value_ptr.*;
}

pub fn getOrCreateMetadataForNav(
    self: *ZigObject,
    macho_file: *MachO,
    nav_index: InternPool.Nav.Index,
) !Symbol.Index {
    const gpa = macho_file.base.comp.gpa;
    const gop = try self.navs.getOrPut(gpa, nav_index);
    if (!gop.found_existing) {
        // Variables without a size never get any code, but may be referred to.
        const ip = &macho_file.base.comp.zcu.?.intern_pool;
        const name = try gpa.print("_{s}", .{ip.getNav(nav_index).fqn.toSlice(ip)});
        defer gpa.free(name);
        const sym_index = try self.newSymbolWithAtom(gpa, try self.addString(gpa, name), macho_file);
        const sym = &self.symbols.items[sym_index];
        if (isThreadlocal(macho_file, nav_index)) {
            sym.flags.tlv = true;
        }
        gop.value_ptr.* = .{ .symbol_index = sym_index };
    }
    return gop.value_ptr.symbol_index;
}

pub fn getOrCreateMetadataForLazySymbol(
    self: *ZigObject,
    macho_file: *MachO,
    pt: Zcu.PerThread,
    lazy_sym: link.File.LazySymbol,
) !Symbol.Index {
    const gop = try self.lazy_syms.getOrPut(pt.zcu.gpa, lazy_sym.ty);
    errdefer _ = if (!gop.found_existing) self.lazy_syms.pop();
    if (!gop.found_existing) gop.value_ptr.* = .{};
    const symbol_index_ptr, const state_ptr = switch (lazy_sym.kind) {
        .code => .{ &gop.value_ptr.text_symbol_index, &gop.value_ptr.text_state },
        .const_data => .{ &gop.value_ptr.const_symbol_index, &gop.value_ptr.const_state },
    };
    switch (state_ptr.*) {
        .unused => symbol_index_ptr.* = try self.newSymbolWithAtom(pt.zcu.gpa, .{}, macho_file),
        .pending_flush => return symbol_index_ptr.*,
        .flushed => {},
    }
    state_ptr.* = .pending_flush;
    const symbol_index = symbol_index_ptr.*;
    // anyerror needs to be deferred until flush
    if (lazy_sym.ty != .anyerror_type) try self.updateLazySymbol(macho_file, pt, lazy_sym, symbol_index);
    return symbol_index;
}

fn isThreadlocal(macho_file: *MachO, nav_index: InternPool.Nav.Index) bool {
    if (!macho_file.base.comp.config.any_non_single_threaded)
        return false;
    const ip = &macho_file.base.comp.zcu.?.intern_pool;
    return ip.getNav(nav_index).resolved.?.@"threadlocal";
}

fn addAtom(self: *ZigObject, allocator: Allocator) !Atom.Index {
    try self.atoms.ensureUnusedCapacity(allocator, 1);
    try self.atoms_extra.ensureUnusedCapacity(allocator, @sizeOf(Atom.Extra));
    return self.addAtomAssumeCapacity();
}

fn addAtomAssumeCapacity(self: *ZigObject) Atom.Index {
    const atom_index: Atom.Index = @intCast(self.atoms.items.len);
    const atom = self.atoms.addOneAssumeCapacity();
    atom.* = .{
        .file = self.index,
        .atom_index = atom_index,
        .extra = self.addAtomExtraAssumeCapacity(.{}),
    };
    return atom_index;
}

pub fn getAtom(self: *ZigObject, atom_index: Atom.Index) ?*Atom {
    if (atom_index == 0) return null;
    assert(atom_index < self.atoms.items.len);
    return &self.atoms.items[atom_index];
}

pub fn getAtoms(self: *ZigObject) []const Atom.Index {
    return self.atoms_indexes.items;
}

fn addAtomExtra(self: *ZigObject, allocator: Allocator, extra: Atom.Extra) !u32 {
    const field = @typeInfo(Atom.Extra).@"struct".field_names;
    try self.atoms_extra.ensureUnusedCapacity(allocator, field.len);
    return self.addAtomExtraAssumeCapacity(extra);
}

fn addAtomExtraAssumeCapacity(self: *ZigObject, extra: Atom.Extra) u32 {
    const index = @as(u32, @intCast(self.atoms_extra.items.len));
    const info = @typeInfo(Atom.Extra).@"struct";
    const field_names = info.field_names;
    const field_types = info.field_types;
    inline for (field_names, field_types) |field_name, field_type| {
        self.atoms_extra.appendAssumeCapacity(switch (field_type) {
            u32 => @field(extra, field_name),
            else => @compileError("bad field type"),
        });
    }
    return index;
}

pub fn getAtomExtra(self: ZigObject, index: u32) Atom.Extra {
    const info = @typeInfo(Atom.Extra).@"struct";
    const field_names = info.field_names;
    const field_types = info.field_types;
    var i: usize = index;
    var result: Atom.Extra = undefined;
    inline for (field_names, field_types) |field_name, field_type| {
        @field(result, field_name) = switch (field_type) {
            u32 => self.atoms_extra.items[i],
            else => @compileError("bad field type"),
        };
        i += 1;
    }
    return result;
}

pub fn setAtomExtra(self: *ZigObject, index: u32, extra: Atom.Extra) void {
    assert(index > 0);
    const info = @typeInfo(Atom.Extra).@"struct";
    const field_names = info.field_names;
    const field_types = info.field_types;
    inline for (field_names, field_types, 0..) |field_name, field_type, i| {
        self.atoms_extra.items[index + i] = switch (field_type) {
            u32 => @field(extra, field_name),
            else => @compileError("bad field type"),
        };
    }
}

fn addSymbol(self: *ZigObject, allocator: Allocator) !Symbol.Index {
    try self.symbols.ensureUnusedCapacity(allocator, 1);
    return self.addSymbolAssumeCapacity();
}

fn addSymbolAssumeCapacity(self: *ZigObject) Symbol.Index {
    const index: Symbol.Index = @intCast(self.symbols.items.len);
    const symbol = self.symbols.addOneAssumeCapacity();
    symbol.* = .{ .file = self.index };
    return index;
}

pub fn getSymbolRef(self: ZigObject, index: Symbol.Index, macho_file: *MachO) MachO.Ref {
    const global_index = self.globals.items[index];
    if (macho_file.resolver.get(global_index)) |ref| return ref;
    return .{ .index = index, .file = self.index };
}

pub fn addSymbolExtra(self: *ZigObject, allocator: Allocator, extra: Symbol.Extra) !u32 {
    const fields = @typeInfo(Symbol.Extra).@"struct".field_names;
    try self.symbols_extra.ensureUnusedCapacity(allocator, fields.len);
    return self.addSymbolExtraAssumeCapacity(extra);
}

fn addSymbolExtraAssumeCapacity(self: *ZigObject, extra: Symbol.Extra) u32 {
    const index = @as(u32, @intCast(self.symbols_extra.items.len));
    const info = @typeInfo(Symbol.Extra).@"struct";
    const field_names = info.field_names;
    const field_types = info.field_types;
    inline for (field_names, field_types) |field_name, field_type| {
        self.symbols_extra.appendAssumeCapacity(switch (field_type) {
            u32 => @field(extra, field_name),
            else => @compileError("bad field type"),
        });
    }
    return index;
}

pub fn getSymbolExtra(self: ZigObject, index: u32) Symbol.Extra {
    const info = @typeInfo(Symbol.Extra).@"struct";
    const field_names = info.field_names;
    const field_types = info.field_types;
    var i: usize = index;
    var result: Symbol.Extra = undefined;
    inline for (field_names, field_types) |field_name, field_type| {
        @field(result, field_name) = switch (field_type) {
            u32 => self.symbols_extra.items[i],
            else => @compileError("bad field type"),
        };
        i += 1;
    }
    return result;
}

pub fn setSymbolExtra(self: *ZigObject, index: u32, extra: Symbol.Extra) void {
    const info = @typeInfo(Symbol.Extra).@"struct";
    const field_names = info.field_names;
    const field_types = info.field_types;
    inline for (field_names, field_types, 0..) |field_name, field_type, i| {
        self.symbols_extra.items[index + i] = switch (field_type) {
            u32 => @field(extra, field_name),
            else => @compileError("bad field type"),
        };
    }
}

fn addString(self: *ZigObject, allocator: Allocator, string: []const u8) !MachO.String {
    const off = try self.strtab.insert(allocator, string);
    return .{ .pos = off, .len = @intCast(string.len + 1) };
}

pub fn getString(self: ZigObject, string: MachO.String) [:0]const u8 {
    if (string.len == 0) return "";
    return self.strtab.buffer.items[string.pos..][0 .. string.len - 1 :0];
}

pub fn asFile(self: *ZigObject) File {
    return .{ .zig_object = self };
}

pub fn fmtSymtab(self: *ZigObject, macho_file: *MachO) std.fmt.Alt(Format, Format.symtab) {
    return .{ .data = .{
        .self = self,
        .macho_file = macho_file,
    } };
}

const Format = struct {
    self: *ZigObject,
    macho_file: *MachO,

    fn symtab(f: Format, w: *Writer) Writer.Error!void {
        try w.writeAll("  symbols\n");
        const self = f.self;
        const macho_file = f.macho_file;
        for (self.symbols.items, 0..) |sym, i| {
            const ref = self.getSymbolRef(@intCast(i), macho_file);
            if (ref.getFile(macho_file) == null) {
                // TODO any better way of handling this?
                try w.print("    {s} : unclaimed\n", .{sym.getName(macho_file)});
            } else {
                try w.print("    {f}\n", .{ref.getSymbol(macho_file).?.fmt(macho_file)});
            }
        }
    }

    fn atoms(f: Format, w: *Writer) Writer.Error!void {
        const self = f.self;
        const macho_file = f.macho_file;
        try w.writeAll("  atoms\n");
        for (self.getAtoms()) |atom_index| {
            const atom = self.getAtom(atom_index) orelse continue;
            try w.print("    {f}\n", .{atom.fmt(macho_file)});
        }
    }
};

pub fn fmtAtoms(self: *ZigObject, macho_file: *MachO) std.fmt.Alt(Format, Format.atoms) {
    return .{ .data = .{
        .self = self,
        .macho_file = macho_file,
    } };
}

const AvMetadata = struct {
    symbol_index: Symbol.Index,
    /// A list of all exports aliases of this Av.
    exports: std.ArrayList(Symbol.Index) = .empty,
};

const LazySymbolMetadata = struct {
    const State = enum { unused, pending_flush, flushed };
    text_symbol_index: Symbol.Index = undefined,
    const_symbol_index: Symbol.Index = undefined,
    text_state: State = .unused,
    const_state: State = .unused,
};

const AtomContents = struct {
    symbol_index: Symbol.Index,
    data: []const u8 = &[0]u8{},

    fn deinit(contents: *AtomContents, allocator: Allocator) void {
        allocator.free(contents.data);
    }
};

const NavTable = std.array_hash_map.Auto(InternPool.Nav.Index, AvMetadata);
const UavTable = std.array_hash_map.Auto(InternPool.Index, AvMetadata);
const LazySymbolTable = std.array_hash_map.Auto(InternPool.Index, LazySymbolMetadata);
const RelocationTable = std.ArrayList(std.ArrayList(Relocation));
const AtomContentsTable = std.array_hash_map.Auto(Atom.Index, AtomContents);

const assert = std.safety.assert;
const builtin = @import("builtin");
const codegen = @import("../../codegen.sig");
const link = @import("../../link.sig");
const log = std.log.scoped(.link);
const macho = std.macho;
const mem = std.mem;
const section_spec = @import("section_spec.sig");
const target_util = @import("../../target.sig");
const trace = @import("../../tracy.sig").trace;
const std = @import("std");
const Writer = std.Io.Writer;

const Allocator = std.mem.Allocator;
const Archive = @import("Archive.sig");
const Atom = @import("Atom.sig");
const Dwarf = @import("../Dwarf.sig");
const File = @import("file.sig").File;
const InternPool = @import("../../InternPool.sig");
const MachO = @import("../MachO.sig");
const Nlist = Object.Nlist;
const Zcu = @import("../../Zcu.sig");
const Object = @import("Object.sig");
const Relocation = @import("Relocation.sig");
const Symbol = @import("Symbol.sig");
const StringTable = @import("../StringTable.sig");
const Type = @import("../../Type.sig");
const Value = @import("../../Value.sig");
const AnalUnit = InternPool.AnalUnit;
const ZigObject = @This();
const zig_unwind = @import("zig_unwind.sig");
