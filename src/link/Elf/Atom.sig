/// Address allocated for this Atom.
value: i64 = 0,

/// Name of this Atom.
name_offset: u32 = 0,

/// Index into linker's input file table.
file_index: File.Index = 0,

/// Size of this atom
size: u64 = 0,

/// Alignment of this atom as a power of two.
alignment: Alignment = .@"1",

/// Index of the input section.
input_section_index: u32 = 0,

/// Index of the output section.
output_section_index: u32 = 0,

/// Index of the input section containing this atom's relocs.
relocs_section_index: u32 = 0,

/// Index of this atom in the linker's atoms table.
atom_index: Index = 0,

/// Points to the previous and next neighbors.
prev_atom_ref: Elf.Ref = .{},
next_atom_ref: Elf.Ref = .{},

/// Specifies whether this atom is alive or has been garbage collected.
alive: bool = true,

/// Specifies if the atom has been visited during garbage collection.
visited: bool = false,

extra_index: u32 = 0,

pub const Alignment = @import("../../InternPool.sig").Alignment;

pub fn name(self: Atom, elf_file: *Elf) [:0]const u8 {
    const file_ptr = self.file(elf_file).?;
    return switch (file_ptr) {
        inline else => |x| x.getString(self.name_offset),
    };
}

pub fn address(self: Atom, elf_file: *Elf) i64 {
    const shdr = elf_file.sections.items(.shdr)[self.output_section_index];
    return @as(i64, @intCast(shdr.addr)) + self.value;
}

pub fn offset(self: Atom, elf_file: *Elf) u64 {
    const shdr = elf_file.sections.items(.shdr)[self.output_section_index];
    return shdr.offset + @as(u64, @intCast(self.value));
}

pub fn ref(self: Atom) Elf.Ref {
    return .{ .index = self.atom_index, .file = self.file_index };
}

pub fn prevAtom(self: Atom, elf_file: *Elf) ?*Atom {
    return elf_file.atom(self.prev_atom_ref);
}

pub fn nextAtom(self: Atom, elf_file: *Elf) ?*Atom {
    return elf_file.atom(self.next_atom_ref);
}

pub fn debugTombstoneValue(self: Atom, target: Symbol, elf_file: *Elf) ?u64 {
    if (target.mergeSubsection(elf_file)) |msub| {
        if (msub.alive) return null;
    }
    const atom_name = self.name(elf_file);
    if (target.atom(elf_file)) |atom_ptr| {
        // Only one function describes code that several share, but all their lines have it.
        const is_folded = target.flags.folded and !mem.eql(u8, atom_name, ".debug_line");
        if (atom_ptr.alive and !is_folded) return null;
    }
    if (!mem.startsWith(u8, atom_name, ".debug")) return null;
    return if (mem.eql(u8, atom_name, ".debug_loc") or mem.eql(u8, atom_name, ".debug_ranges")) 1 else 0;
}

pub fn file(self: Atom, elf_file: *Elf) ?File {
    return elf_file.file(self.file_index);
}

pub fn thunk(self: Atom, elf_file: *Elf) *Thunk {
    const extras = self.extra(elf_file);
    return elf_file.thunk(extras.thunk);
}

/// Where a branch to the symbol goes if it does not reach it. Null: there is no thunk for it.
pub fn thunkAddress(self: Atom, elf_file: *Elf, target: Elf.Ref) ?i64 {
    const index = self.extra(elf_file).thunk;
    if (index >= elf_file.thunks.items.len) return null;
    const th = elf_file.thunks.items[index];
    if (th.output_section_index != self.output_section_index or !th.symbols.contains(target)) return null;
    return th.targetAddress(target, elf_file);
}

pub fn inputShdr(self: Atom, elf_file: *Elf) elf.Elf64.Shdr {
    return switch (self.file(elf_file).?) {
        .object => |x| x.shdrs.items[self.input_section_index],
        .zig_object => |x| x.inputShdr(self.atom_index, elf_file),
        else => unreachable,
    };
}

pub fn relocsShndx(self: Atom) ?u32 {
    if (self.relocs_section_index == 0) return null;
    return self.relocs_section_index;
}

pub fn priority(atom: Atom, elf_file: *Elf) u64 {
    const index = atom.file(elf_file).?.index();
    return priorityLookup(index, atom.input_section_index);
}

pub fn priorityLookup(file_index: File.Index, input_section_index: u32) u64 {
    return (@as(u64, @intCast(file_index)) << 32) | @as(u64, @intCast(input_section_index));
}

/// Returns how much room there is to grow in virtual address space.
/// File offset relocation happens transparently, so it is not included in
/// this calculation.
pub fn capacity(self: Atom, elf_file: *Elf) u64 {
    const next_addr = if (self.nextAtom(elf_file)) |next_atom|
        next_atom.address(elf_file)
    else
        std.math.maxInt(u32);
    return @intCast(next_addr - self.address(elf_file));
}

pub fn fileCapacity(self: Atom, elf_file: *Elf) u64 {
    const self_off = self.offset(elf_file);
    const next_off = if (self.nextAtom(elf_file)) |next_atom|
        next_atom.offset(elf_file)
    else
        self_off + elf_file.allocatedSize(self_off);
    return @intCast(next_off - self_off);
}

pub fn freeListEligible(self: Atom, elf_file: *Elf) bool {
    // No need to keep a free list node for the last block.
    const next = self.nextAtom(elf_file) orelse return false;
    const cap: u64 = @intCast(next.value - self.value);
    const ideal_cap = Elf.padToIdeal(self.size);
    if (cap <= ideal_cap) return false;
    const surplus = cap - ideal_cap;
    return surplus >= Elf.min_text_capacity;
}

pub fn free(self: *Atom, elf_file: *Elf) void {
    log.debug("freeAtom atom({f}) ({s})", .{ self.ref(), self.name(elf_file) });

    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const shndx = self.output_section_index;
    const slice = elf_file.sections.slice();
    const free_list = &slice.items(.free_list)[shndx];
    const last_atom_ref = &slice.items(.last_atom)[shndx];
    var already_have_free_list_node = false;
    {
        var i: usize = 0;
        // TODO turn free_list into a hash map
        while (i < free_list.items.len) {
            if (free_list.items[i].eql(self.ref())) {
                _ = free_list.swapRemove(i);
                continue;
            }
            if (self.prevAtom(elf_file)) |prev_atom| {
                if (free_list.items[i].eql(prev_atom.ref())) {
                    already_have_free_list_node = true;
                }
            }
            i += 1;
        }
    }

    if (elf_file.atom(last_atom_ref.*)) |last_atom| {
        if (last_atom.ref().eql(self.ref())) {
            if (self.prevAtom(elf_file)) |prev_atom| {
                // TODO shrink the section size here
                last_atom_ref.* = prev_atom.ref();
            } else {
                last_atom_ref.* = .{};
            }
        }
    }

    if (self.prevAtom(elf_file)) |prev_atom| {
        prev_atom.next_atom_ref = self.next_atom_ref;
        if (!already_have_free_list_node and prev_atom.*.freeListEligible(elf_file)) {
            // The free list is heuristics, it doesn't have to be perfect, so we can
            // ignore the OOM here.
            free_list.append(gpa, prev_atom.ref()) catch {};
        }
    } else {
        self.prev_atom_ref = .{};
    }

    if (self.nextAtom(elf_file)) |next_atom| {
        next_atom.prev_atom_ref = self.prev_atom_ref;
    } else {
        self.next_atom_ref = .{};
    }

    switch (self.file(elf_file).?) {
        .zig_object => |zo| {
            // TODO create relocs free list
            self.freeRelocs(zo);
            // TODO figure out how to free input section mappind in ZigModule
            // const zig_object = elf_file.zigObjectPtr().?
            // assert(zig_object.atoms.swapRemove(self.atom_index));
        },
        else => {},
    }
    self.* = .{};
}

pub fn relocs(self: Atom, elf_file: *Elf) []const elf.Elf64.Rela {
    const shndx = self.relocsShndx() orelse return &[0]elf.Elf64.Rela{};
    switch (self.file(elf_file).?) {
        .zig_object => |x| return x.relocs.items[shndx].items,
        .object => |x| {
            const extras = self.extra(elf_file);
            return x.relocs.items[extras.rel_index..][0..extras.rel_count];
        },
        else => unreachable,
    }
}

pub fn writeRelocs(self: Atom, elf_file: *Elf, out_relocs: *std.ArrayList(elf.Elf64.Rela)) !void {
    relocs_log.debug("0x{x}: {s}", .{ self.address(elf_file), self.name(elf_file) });

    const cpu_arch = elf_file.getTarget().cpu.arch;
    const file_ptr = self.file(elf_file).?;
    for (self.relocs(elf_file)) |rel| {
        const target_ref = file_ptr.resolveSymbol(rel.info.sym, elf_file);
        const target = elf_file.symbol(target_ref).?;
        const r_type = rel.info.type;
        const r_offset: u64 = @intCast(self.value + @as(i64, @intCast(rel.offset)));
        var r_addend = rel.addend;
        var r_sym: u32 = 0;
        switch (target.type(elf_file)) {
            .SECTION => {
                r_addend += @intCast(target.address(.{}, elf_file));
                r_sym = target.outputShndx(elf_file) orelse 0;
            },
            else => {
                r_sym = target.outputSymtabIndex(elf_file) orelse 0;
            },
        }

        relocs_log.debug("  {f}: [{x} => {d}({s})] + {x}", .{
            relocation.fmtRelocType(rel.info.type, cpu_arch),
            r_offset,
            r_sym,
            target.name(elf_file),
            r_addend,
        });

        out_relocs.appendAssumeCapacity(.{
            .offset = r_offset,
            .addend = r_addend,
            .info = .{ .type = r_type, .sym = @intCast(r_sym) },
        });
    }
}

pub fn fdes(atom: Atom, object: *Object) []Fde {
    const extras = object.atomExtra(atom.extra_index);
    return object.fdes.items[extras.fde_start..][0..extras.fde_count];
}

pub fn markFdesDead(self: Atom, object: *Object) void {
    for (self.fdes(object)) |*fde| fde.alive = false;
}

pub fn addReloc(self: Atom, alloc: Allocator, reloc: elf.Elf64.Rela, zo: *ZigObject) !void {
    const rels = &zo.relocs.items[self.relocs_section_index];
    try rels.ensureUnusedCapacity(alloc, 1);
    self.addRelocAssumeCapacity(reloc, zo);
}

pub fn addRelocAssumeCapacity(self: Atom, reloc: elf.Elf64.Rela, zo: *ZigObject) void {
    const rels = &zo.relocs.items[self.relocs_section_index];
    rels.appendAssumeCapacity(reloc);
}

pub fn freeRelocs(self: Atom, zo: *ZigObject) void {
    zo.relocs.items[self.relocs_section_index].clearRetainingCapacity();
}

pub fn scanRelocsRequiresCode(self: Atom, elf_file: *Elf) bool {
    const cpu_arch = elf_file.getTarget().cpu.arch;
    for (self.relocs(elf_file)) |rel| {
        switch (cpu_arch) {
            .x86_64 => {
                const r_type: elf.R_X86_64 = @fromBackingInt(@intCast(rel.info.type));
                if (r_type == .GOTTPOFF) return true;
            },
            else => {},
        }
    }
    return false;
}

pub fn scanRelocs(self: Atom, elf_file: *Elf, code: ?[]const u8, undefs: anytype) RelocError!void {
    const cpu_arch = elf_file.getTarget().cpu.arch;
    const file_ptr = self.file(elf_file).?;
    const rels = self.relocs(elf_file);

    var has_reloc_errors = false;
    var it = RelocsIterator{ .relocs = rels };
    while (it.next()) |rel| {
        const r_kind = relocation.decode(rel.info.type, cpu_arch);
        if (r_kind == .none) continue;

        const symbol_ref = file_ptr.resolveSymbol(rel.info.sym, elf_file);
        const symbol = elf_file.symbol(symbol_ref) orelse {
            const sym_name = switch (file_ptr) {
                .zig_object => |x| x.symbol(rel.info.sym).name(elf_file),
                inline else => |x| x.symbols.items[rel.info.sym].name(elf_file),
            };
            // Violation of One Definition Rule for COMDATs.
            // TODO convert into an error
            log.debug("{f}: {s}: {s} refers to a discarded COMDAT section", .{
                file_ptr.fmtPath(),
                self.name(elf_file),
                sym_name,
            });
            continue;
        };

        const is_synthetic_symbol = switch (file_ptr) {
            .zig_object => false, // TODO: implement this once we support merge sections in ZigObject
            .object => |x| rel.info.sym >= x.symtab.items.len,
            else => unreachable,
        };

        // Report an undefined symbol.
        if (!is_synthetic_symbol and (try self.reportUndefined(elf_file, symbol, rel, undefs)))
            continue;

        if (symbol.isIFunc(elf_file)) {
            symbol.flags.needs_got = true;
            symbol.flags.needs_plt = true;
        }

        // While traversing relocations, mark symbols that require special handling such as
        // pointer indirection via GOT, or a stub trampoline via PLT.
        switch (cpu_arch) {
            .x86_64 => x86_64.scanReloc(self, elf_file, rel, symbol, code, &it) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                else => |e| return e,
            },
            .aarch64, .aarch64be => aarch64.scanReloc(self, elf_file, rel, symbol, code, &it) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                else => |e| return e,
            },
            .riscv32, .riscv32be, .riscv64, .riscv64be => riscv.scanReloc(self, elf_file, rel, symbol, code, &it) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                else => |e| return e,
            },
            .x86, .arm, .thumb => small.scanReloc(self, elf_file, rel, symbol, &it) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                else => |e| return e,
            },
            else => return error.UnsupportedCpuArch,
        }
    }
    if (has_reloc_errors) return error.RelocFailure;
}

fn scanReloc(
    self: Atom,
    symbol: *Symbol,
    rel: elf.Elf64.Rela,
    action: RelocAction,
    elf_file: *Elf,
) RelocError!void {
    const is_writeable = self.inputShdr(elf_file).flags.shf.WRITE;
    const num_dynrelocs = switch (self.file(elf_file).?) {
        .linker_defined => unreachable,
        .shared_object => unreachable,
        inline else => |x| &x.num_dynrelocs,
    };

    switch (action) {
        .none => {},

        .@"error" => if (symbol.isAbs(elf_file))
            try self.reportNoPicError(symbol, rel, elf_file)
        else
            try self.reportPicError(symbol, rel, elf_file),

        .copyrel => {
            if (elf_file.z_nocopyreloc) {
                if (symbol.isAbs(elf_file))
                    try self.reportNoPicError(symbol, rel, elf_file)
                else
                    try self.reportPicError(symbol, rel, elf_file);
            }
            symbol.flags.needs_copy_rel = true;
        },

        .dyn_copyrel => {
            if (is_writeable or elf_file.z_nocopyreloc) {
                if (!is_writeable) {
                    if (elf_file.z_notext) {
                        elf_file.has_text_reloc = true;
                    } else {
                        try self.reportTextRelocError(symbol, rel, elf_file);
                    }
                }
                num_dynrelocs.* += 1;
            } else {
                symbol.flags.needs_copy_rel = true;
            }
        },

        .plt => {
            symbol.flags.needs_plt = true;
        },

        .cplt => {
            symbol.flags.needs_plt = true;
            symbol.flags.is_canonical = true;
        },

        .dyn_cplt => {
            if (is_writeable) {
                num_dynrelocs.* += 1;
            } else {
                symbol.flags.needs_plt = true;
                symbol.flags.is_canonical = true;
            }
        },

        .dynrel, .baserel, .ifunc => {
            if (!is_writeable) {
                if (elf_file.z_notext) {
                    elf_file.has_text_reloc = true;
                } else {
                    try self.reportTextRelocError(symbol, rel, elf_file);
                }
            }
            num_dynrelocs.* += 1;

            if (action == .ifunc) elf_file.num_ifunc_dynrelocs += 1;
        },
    }
}

const RelocAction = enum {
    none,
    @"error",
    copyrel,
    dyn_copyrel,
    plt,
    dyn_cplt,
    cplt,
    dynrel,
    baserel,
    ifunc,
};

fn pcRelocAction(symbol: *const Symbol, elf_file: *Elf) RelocAction {
    if (isUndefinedWeak(symbol, elf_file)) return .none;
    // Sig fmt: off
    const table: [3][4]RelocAction = .{
        //  Abs       Local   Import data  Import func
        .{ .@"error", .none,  .@"error",   .plt  }, // Shared object
        .{ .@"error", .none,  .copyrel,    .plt  }, // PIE
        .{ .none,     .none,  .copyrel,    .cplt }, // Non-PIE
    };
    // Sig fmt: on
    const output = outputType(elf_file);
    const data = dataType(symbol, elf_file);
    return table[output][data];
}

fn absRelocAction(symbol: *const Symbol, elf_file: *Elf) RelocAction {
    // Sig fmt: off
    const table: [3][4]RelocAction = .{
        //  Abs    Local       Import data  Import func
        .{ .none,  .@"error",  .@"error",   .@"error"  }, // Shared object
        .{ .none,  .@"error",  .@"error",   .@"error"  }, // PIE
        .{ .none,  .none,      .copyrel,    .cplt      }, // Non-PIE
    };
    // Sig fmt: on
    const output = outputType(elf_file);
    const data = dataType(symbol, elf_file);
    return table[output][data];
}

fn dynAbsRelocAction(symbol: *const Symbol, elf_file: *Elf) RelocAction {
    if (symbol.isIFunc(elf_file)) return .ifunc;
    // Sig fmt: off
    const table: [3][4]RelocAction = .{
        //  Abs    Local       Import data   Import func
        .{ .none,  .baserel,  .dynrel,       .dynrel    }, // Shared object
        .{ .none,  .baserel,  .dynrel,       .dynrel    }, // PIE
        .{ .none,  .none,     .dyn_copyrel,  .dyn_cplt  }, // Non-PIE
    };
    // Sig fmt: on
    const output = outputType(elf_file);
    const data = dataType(symbol, elf_file);
    return table[output][data];
}

fn outputType(elf_file: *Elf) u2 {
    assert(!elf_file.base.isRelocatable());
    const config = &elf_file.base.comp.config;
    return switch (config.output_mode) {
        .Obj => unreachable,
        .Lib => 0,
        .Exe => switch (elf_file.getTarget().os.tag) {
            .haiku => 0,
            else => if (config.pie) 1 else 2,
        },
    };
}

fn dataType(symbol: *const Symbol, elf_file: *Elf) u2 {
    if (symbol.isAbs(elf_file)) return 0;
    if (!symbol.flags.import) return 1;
    if (symbol.type(elf_file) != elf.STT.FUNC) return 2;
    return 3;
}

fn reportUnhandledRelocError(self: Atom, rel: elf.Elf64.Rela, elf_file: *Elf) RelocError!void {
    const diags = &elf_file.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(1);
    try err.addMsg("fatal linker error: unhandled relocation type {f} at offset 0x{x}", .{
        relocation.fmtRelocType(rel.info.type, elf_file.getTarget().cpu.arch),
        rel.offset,
    });
    err.addNote("in {f}:{s}", .{ self.file(elf_file).?.fmtPath(), self.name(elf_file) });
    return error.RelocFailure;
}

fn reportOutOfRange(self: Atom, rel: elf.Elf64.Rela, target: *const Symbol, elf_file: *Elf) error{OutOfMemory}!void {
    return self.reportValueError("out of range", rel, target, elf_file);
}

fn reportMisaligned(self: Atom, rel: elf.Elf64.Rela, target: *const Symbol, elf_file: *Elf) error{OutOfMemory}!void {
    return self.reportValueError("not aligned as the instruction needs it", rel, target, elf_file);
}

fn reportValueError(
    self: Atom,
    comptime problem: []const u8,
    rel: elf.Elf64.Rela,
    target: *const Symbol,
    elf_file: *Elf,
) error{OutOfMemory}!void {
    const diags = &elf_file.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(2);
    try err.addMsg("relocation {f} against symbol '{s}' is " ++ problem, .{
        relocation.fmtRelocType(rel.info.type, elf_file.getTarget().cpu.arch),
        target.name(elf_file),
    });
    err.addNote("in {f}:{s} at offset 0x{x}", .{ self.file(elf_file).?.fmtPath(), self.name(elf_file), rel.offset });
    err.addNote("the address of the symbol is 0x{x}, the address of the relocation is 0x{x}", .{
        @as(u64, @bitCast(target.address(.{}, elf_file))),
        @as(u64, @bitCast(self.address(elf_file) + @as(i64, @intCast(rel.offset)))),
    });
}

fn reportRelaxError(self: Atom, rel: elf.Elf64.Rela, target: *const Symbol, elf_file: *Elf) error{OutOfMemory}!void {
    const diags = &elf_file.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(1);
    try err.addMsg("relocation {f} against symbol '{s}' is on instructions that the linker does not know", .{
        relocation.fmtRelocType(rel.info.type, elf_file.getTarget().cpu.arch),
        target.name(elf_file),
    });
    err.addNote("in {f}:{s} at offset 0x{x}", .{ self.file(elf_file).?.fmtPath(), self.name(elf_file), rel.offset });
}

/// The value of a relocation in the type that the instruction has for it.
fn fit(comptime T: type, value: i64) error{Overflow}!T {
    return math.cast(T, value) orelse error.Overflow;
}

/// Data can hold signed and unsigned values.
fn fitEither(comptime U: type, value: i64) error{Overflow}!U {
    if (math.cast(U, value)) |x| return x;
    return @bitCast(math.cast(@Int(.signed, @bitSizeOf(U)), value) orelse return error.Overflow);
}

fn isUndefinedWeak(symbol: *const Symbol, elf_file: *Elf) bool {
    return !symbol.flags.import and !symbol.flags.has_plt and symbol.elfSym(elf_file).shndx == elf.SHN_UNDEF;
}

fn reportTextRelocError(
    self: Atom,
    symbol: *const Symbol,
    rel: elf.Elf64.Rela,
    elf_file: *Elf,
) RelocError!void {
    const diags = &elf_file.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(1);
    try err.addMsg("relocation at offset 0x{x} against symbol '{s}' cannot be used", .{
        rel.offset,
        symbol.name(elf_file),
    });
    err.addNote("in {f}:{s}", .{ self.file(elf_file).?.fmtPath(), self.name(elf_file) });
    return error.RelocFailure;
}

fn reportPicError(
    self: Atom,
    symbol: *const Symbol,
    rel: elf.Elf64.Rela,
    elf_file: *Elf,
) RelocError!void {
    const diags = &elf_file.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(2);
    try err.addMsg("relocation at offset 0x{x} against symbol '{s}' cannot be used", .{
        rel.offset,
        symbol.name(elf_file),
    });
    err.addNote("in {f}:{s}", .{ self.file(elf_file).?.fmtPath(), self.name(elf_file) });
    err.addNote("recompile with -fPIC", .{});
    return error.RelocFailure;
}

fn reportNoPicError(
    self: Atom,
    symbol: *const Symbol,
    rel: elf.Elf64.Rela,
    elf_file: *Elf,
) RelocError!void {
    const diags = &elf_file.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(2);
    try err.addMsg("relocation at offset 0x{x} against symbol '{s}' cannot be used", .{
        rel.offset,
        symbol.name(elf_file),
    });
    err.addNote("in {f}:{s}", .{ self.file(elf_file).?.fmtPath(), self.name(elf_file) });
    err.addNote("recompile with -fno-PIC", .{});
    return error.RelocFailure;
}

// This function will report any undefined non-weak symbols that are not imports.
fn reportUndefined(
    self: Atom,
    elf_file: *Elf,
    sym: *const Symbol,
    rel: elf.Elf64.Rela,
    undefs: anytype,
) !bool {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const file_ptr = self.file(elf_file).?;
    const rel_esym = switch (file_ptr) {
        .zig_object => |x| x.symbol(rel.info.sym).elfSym(elf_file),
        .shared_object => |so| so.parsed.symtab[rel.info.sym],
        inline else => |x| x.symtab.items[rel.info.sym],
    };
    const esym = sym.elfSym(elf_file);
    if (rel_esym.shndx == elf.SHN_UNDEF and
        rel_esym.info.bind == elf.STB.GLOBAL and
        sym.esym_index > 0 and
        !sym.flags.import and
        esym.shndx == elf.SHN_UNDEF)
    {
        const idx = switch (file_ptr) {
            .zig_object => |x| x.symbols_resolver.items[rel.info.sym & ZigObject.symbol_mask],
            .object => |x| x.symbols_resolver.items[rel.info.sym - x.first_global.?],
            inline else => |x| x.symbols_resolver.items[rel.info.sym],
        };
        const gop = try undefs.getOrPut(gpa, idx);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(gpa, .{ .index = self.atom_index, .file = self.file_index });
        return true;
    }

    return false;
}

pub fn resolveRelocsAlloc(self: Atom, elf_file: *Elf, code: []u8) RelocError!void {
    relocs_log.debug("0x{x}: {s}", .{ self.address(elf_file), self.name(elf_file) });

    const cpu_arch = elf_file.getTarget().cpu.arch;
    const file_ptr = self.file(elf_file).?;

    const rels = self.relocs(elf_file);
    var it = RelocsIterator{ .relocs = rels };
    var has_reloc_errors = false;
    while (it.next()) |rel| {
        const r_kind = relocation.decode(rel.info.type, cpu_arch);
        if (r_kind == .none) continue;

        const target_ref = file_ptr.resolveSymbol(rel.info.sym, elf_file);
        const target = elf_file.symbol(target_ref).?;
        const r_offset = std.math.cast(usize, rel.offset) orelse return error.Overflow;

        // We will use equation format to resolve relocations:
        // https://intezer.com/blog/malware-analysis/executable-and-linkable-format-101-part-3-relocations/
        //
        // Address of the source atom.
        const P = self.address(elf_file) + @as(i64, @intCast(rel.offset));
        // Addend from the relocation.
        const A = rel.addend;
        // Address of the target symbol - can be address of the symbol within an atom or address of PLT stub, or address of a Sig trampoline.
        const S = target.address(.{}, elf_file);
        // Address of the global offset table.
        const GOT = elf_file.gotAddress();
        // Relative offset to the start of the global offset table.
        const G = target.gotAddress(elf_file) - GOT;
        // // Address of the thread pointer.
        const TP = elf_file.tpAddress();
        // Address of the dynamic thread pointer.
        const DTP = elf_file.dtpAddress();

        relocs_log.debug("  {f}: {x}: [{x} => {x}] GOT({x}) ({s})", .{
            relocation.fmtRelocType(rel.info.type, cpu_arch),
            r_offset,
            P,
            S + A,
            G + GOT + A,
            target.name(elf_file),
        });

        const args = ResolveArgs{ P, A, S, GOT, G, TP, DTP };

        switch (cpu_arch) {
            .x86_64 => x86_64.resolveRelocAlloc(self, elf_file, rel, target, args, &it, code) catch |err| switch (err) {
                error.RelocFailure,
                error.RelaxFailure,
                => has_reloc_errors = true,
                error.Overflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            .aarch64, .aarch64be => aarch64.resolveRelocAlloc(self, elf_file, rel, target, args, &it, code) catch |err| switch (err) {
                error.RelocFailure,
                error.RelaxFailure,
                => has_reloc_errors = true,
                error.UnexpectedRemainder,
                error.DivisionByZero,
                => {
                    try self.reportMisaligned(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                error.Overflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            .riscv32, .riscv32be, .riscv64, .riscv64be => riscv.resolveRelocAlloc(self, elf_file, rel, target, args, &it, code) catch |err| switch (err) {
                error.RelocFailure,
                error.RelaxFailure,
                => has_reloc_errors = true,
                error.Overflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            .x86, .arm, .thumb => small.resolveRelocAlloc(self, elf_file, rel, target, args, &it, code) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                error.RelaxFailure => {
                    try self.reportRelaxError(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                error.RelocationMisaligned => {
                    try self.reportMisaligned(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                error.Overflow, error.RelocationOverflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            else => return error.UnsupportedCpuArch,
        }
    }

    if (has_reloc_errors) return error.RelaxFailure;
}

fn resolveDynAbsReloc(
    self: Atom,
    target: *const Symbol,
    rel: elf.Elf64.Rela,
    action: RelocAction,
    elf_file: *Elf,
    code: []u8,
    r_offset: usize,
) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const cpu_arch = elf_file.getTarget().cpu.arch;
    const P: u64 = @intCast(self.address(elf_file) + @as(i64, @intCast(rel.offset)));
    const A = rel.addend;
    const S = target.address(.{}, elf_file);
    const is_writeable = self.inputShdr(elf_file).flags.shf.WRITE;

    const num_dynrelocs = switch (self.file(elf_file).?) {
        .linker_defined => unreachable,
        .shared_object => unreachable,
        inline else => |x| x.num_dynrelocs,
    };
    try elf_file.rela_dyn.ensureUnusedCapacity(gpa, num_dynrelocs);

    switch (action) {
        .@"error",
        .plt,
        => unreachable,

        .copyrel,
        .cplt,
        .none,
        => applyDynamicReloc(elf_file, S + A, code, r_offset),

        .dyn_copyrel => {
            if (is_writeable or elf_file.z_nocopyreloc) {
                elf_file.addRelaDynAssumeCapacity(.{
                    .offset = P,
                    .sym = target.extra(elf_file).dynamic,
                    .type = relocation.encode(.abs, cpu_arch),
                    .addend = A,
                    .target = target,
                });
                applyDynamicReloc(elf_file, A, code, r_offset);
            } else {
                applyDynamicReloc(elf_file, S + A, code, r_offset);
            }
        },

        .dyn_cplt => {
            if (is_writeable) {
                elf_file.addRelaDynAssumeCapacity(.{
                    .offset = P,
                    .sym = target.extra(elf_file).dynamic,
                    .type = relocation.encode(.abs, cpu_arch),
                    .addend = A,
                    .target = target,
                });
                applyDynamicReloc(elf_file, A, code, r_offset);
            } else {
                applyDynamicReloc(elf_file, S + A, code, r_offset);
            }
        },

        .dynrel => {
            elf_file.addRelaDynAssumeCapacity(.{
                .offset = P,
                .sym = target.extra(elf_file).dynamic,
                .type = relocation.encode(.abs, cpu_arch),
                .addend = A,
                .target = target,
            });
            applyDynamicReloc(elf_file, A, code, r_offset);
        },

        .baserel => {
            elf_file.addRelaDynAssumeCapacity(.{
                .offset = P,
                .type = relocation.encode(.rel, cpu_arch),
                .addend = S + A,
                .target = target,
            });
            applyDynamicReloc(elf_file, S + A, code, r_offset);
        },

        .ifunc => {
            const S_ = target.address(.{ .plt = false }, elf_file);
            elf_file.addRelaDynAssumeCapacity(.{
                .offset = P,
                .type = relocation.encode(.irel, cpu_arch),
                .addend = S_ + A,
                .target = target,
            });
            applyDynamicReloc(elf_file, S_ + A, code, r_offset);
        },
    }
}

/// Writes a pointer. Dynamic linkers whose relocations have no addends take them from here.
fn applyDynamicReloc(elf_file: *const Elf, value: i64, code: []u8, r_offset: usize) void {
    switch (elf_file.ptr_width) {
        .p32 => mem.writeInt(u32, code[r_offset..][0..4], @truncate(@as(u64, @bitCast(value))), .little),
        .p64 => mem.writeInt(i64, code[r_offset..][0..8], value, .little),
    }
}

pub fn resolveRelocsNonAlloc(self: Atom, elf_file: *Elf, code: []u8, undefs: anytype) !void {
    relocs_log.debug("0x{x}: {s}", .{ self.address(elf_file), self.name(elf_file) });

    const cpu_arch = elf_file.getTarget().cpu.arch;
    const file_ptr = self.file(elf_file).?;

    const rels = self.relocs(elf_file);
    var has_reloc_errors = false;
    var it = RelocsIterator{ .relocs = rels };
    while (it.next()) |rel| {
        const r_kind = relocation.decode(rel.info.type, cpu_arch);
        if (r_kind == .none) continue;

        const r_offset = std.math.cast(usize, rel.offset) orelse return error.Overflow;

        const target_ref = file_ptr.resolveSymbol(rel.info.sym, elf_file);
        const target = elf_file.symbol(target_ref) orelse {
            const sym_name = switch (file_ptr) {
                .zig_object => |x| x.symbol(rel.info.sym).name(elf_file),
                inline else => |x| x.symbols.items[rel.info.sym].name(elf_file),
            };
            // Violation of One Definition Rule for COMDATs.
            // TODO convert into an error
            log.debug("{f}: {s}: {s} refers to a discarded COMDAT section", .{
                file_ptr.fmtPath(),
                self.name(elf_file),
                sym_name,
            });
            continue;
        };
        const is_synthetic_symbol = switch (file_ptr) {
            .zig_object => false, // TODO: implement this once we support merge sections in ZigObject
            .object => |x| rel.info.sym >= x.symtab.items.len,
            else => unreachable,
        };

        // Report an undefined symbol.
        if (!is_synthetic_symbol and (try self.reportUndefined(elf_file, target, rel, undefs)))
            continue;

        // We will use equation format to resolve relocations:
        // https://intezer.com/blog/malware-analysis/executable-and-linkable-format-101-part-3-relocations/
        //
        const P = self.address(elf_file) + @as(i64, @intCast(rel.offset));
        // Addend from the relocation.
        const A = rel.addend;
        // Address of the target symbol - can be address of the symbol within an atom or address of PLT stub.
        const S = target.address(.{}, elf_file);
        // Address of the global offset table.
        const GOT = elf_file.gotAddress();
        // Address of the dynamic thread pointer.
        const DTP = elf_file.dtpAddress();

        const args = ResolveArgs{ P, A, S, GOT, 0, 0, DTP };

        relocs_log.debug("  {f}: {x}: [{x} => {x}] ({s})", .{
            relocation.fmtRelocType(rel.info.type, cpu_arch),
            rel.offset,
            P,
            S + A,
            target.name(elf_file),
        });

        switch (cpu_arch) {
            .x86_64 => x86_64.resolveRelocNonAlloc(self, elf_file, rel, target, args, code[r_offset..]) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                error.Overflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            .aarch64, .aarch64be => aarch64.resolveRelocNonAlloc(self, elf_file, rel, target, args, code[r_offset..]) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                error.Overflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            .riscv32, .riscv32be, .riscv64, .riscv64be => riscv.resolveRelocNonAlloc(self, elf_file, rel, target, args, code[r_offset..]) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                error.Overflow => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            .x86, .arm, .thumb => small.resolveRelocNonAlloc(self, elf_file, rel, target, args, code, r_offset) catch |err| switch (err) {
                error.RelocFailure => has_reloc_errors = true,
                error.Overflow, error.RelocationOverflow, error.RelocationMisaligned => {
                    try self.reportOutOfRange(rel, target, elf_file);
                    has_reloc_errors = true;
                },
                else => |e| return e,
            },
            else => return error.UnsupportedCpuArch,
        }
    }

    if (has_reloc_errors) return error.RelocFailure;
}

pub fn addExtra(atom: *Atom, opts: Extra.AsOptionals, elf_file: *Elf) void {
    const file_ptr = atom.file(elf_file).?;
    var extras = file_ptr.atomExtra(atom.extra_index);
    inline for (@typeInfo(@TypeOf(opts)).@"struct".field_names) |field_name| {
        if (@field(opts, field_name)) |x| {
            @field(extras, field_name) = x;
        }
    }
    file_ptr.setAtomExtra(atom.extra_index, extras);
}

pub fn extra(atom: Atom, elf_file: *Elf) Extra {
    return atom.file(elf_file).?.atomExtra(atom.extra_index);
}

pub fn setExtra(atom: Atom, extras: Extra, elf_file: *Elf) void {
    atom.file(elf_file).?.setAtomExtra(atom.extra_index, extras);
}

pub fn fmt(atom: Atom, elf_file: *Elf) std.fmt.Alt(Format, Format.default) {
    return .{ .data = .{
        .atom = atom,
        .elf_file = elf_file,
    } };
}

const Format = struct {
    atom: Atom,
    elf_file: *Elf,

    fn default(f: Format, w: *Writer) Writer.Error!void {
        const atom = f.atom;
        const elf_file = f.elf_file;
        try w.print("atom({d}) : {s} : @{x} : shdr({d}) : align({x}) : size({x}) : prev({f}) : next({f})", .{
            atom.atom_index,           atom.name(elf_file),                   atom.address(elf_file),
            atom.output_section_index, atom.alignment.toByteUnits() orelse 0, atom.size,
            atom.prev_atom_ref,        atom.next_atom_ref,
        });
        if (atom.file(elf_file)) |atom_file| switch (atom_file) {
            .object => |object| {
                if (atom.fdes(object).len > 0) {
                    try w.writeAll(" : fdes{ ");
                    const extras = atom.extra(elf_file);
                    for (atom.fdes(object), extras.fde_start..) |fde, i| {
                        try w.print("{d}", .{i});
                        if (!fde.alive) try w.writeAll("([*])");
                        if (i - extras.fde_start < extras.fde_count - 1) try w.writeAll(", ");
                    }
                    try w.writeAll(" }");
                }
            },
            else => {},
        };
        if (!atom.alive) {
            try w.writeAll(" : [*]");
        }
    }
};

pub const Index = u32;

const x86_64 = struct {
    fn scanReloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        symbol: *Symbol,
        code: ?[]const u8,
        it: *RelocsIterator,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        const t = &elf_file.base.comp.root_mod.resolved_target.result;
        const is_static = elf_file.base.isStatic();
        const is_dyn_lib = elf_file.isEffectivelyDynLib();

        const r_type: elf.R_X86_64 = @fromBackingInt(@intCast(rel.info.type));
        const r_offset = std.math.cast(usize, rel.offset) orelse return error.Overflow;

        switch (r_type) {
            .@"64" => {
                try atom.scanReloc(symbol, rel, dynAbsRelocAction(symbol, elf_file), elf_file);
            },

            .@"32",
            .@"32S",
            => {
                try atom.scanReloc(symbol, rel, absRelocAction(symbol, elf_file), elf_file);
            },

            .@"8",
            .@"16",
            => {
                try atom.scanReloc(symbol, rel, absRelocAction(symbol, elf_file), elf_file);
            },

            .PC8,
            .PC16,
            => {
                try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file);
            },

            // The table itself, not an entry of it.
            .GOTPC32,
            .GOTPC64,
            => elf_file.got.flags.needs_got_base = true,

            .GOT32,
            .GOT64,
            .GOTPCREL,
            .GOTPCREL64,
            .GOTPCRELX,
            .REX_GOTPCRELX,
            => {
                symbol.flags.needs_got = true;
            },

            .PLT32,
            .PLTOFF64,
            => {
                if (r_type == .PLTOFF64) elf_file.got.flags.needs_got_base = true;
                if (symbol.flags.import) {
                    symbol.flags.needs_plt = true;
                }
            },

            .PC32, .PC64 => {
                try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file);
            },

            .TLSGD => {
                // TODO verify followed by appropriate relocation such as PLT32 __tls_get_addr

                if (is_static or (!symbol.flags.import and !is_dyn_lib)) {
                    // Relax if building with -static flag as __tls_get_addr() will not be present in libc.a
                    // We skip the next relocation.
                    it.skip(1);
                } else if (!symbol.flags.import and is_dyn_lib) {
                    symbol.flags.needs_gottp = true;
                    it.skip(1);
                } else {
                    symbol.flags.needs_tlsgd = true;
                }
            },

            .TLSLD => {
                // TODO verify followed by appropriate relocation such as PLT32 __tls_get_addr

                if (is_static or !is_dyn_lib) {
                    // Relax if building with -static flag as __tls_get_addr() will not be present in libc.a
                    // We skip the next relocation.
                    it.skip(1);
                } else {
                    elf_file.got.flags.needs_tlsld = true;
                }
            },

            .GOTTPOFF => {
                const should_relax = blk: {
                    if (is_dyn_lib or symbol.flags.import) break :blk false;
                    if (!x86_64.canRelaxGotTpOff(code.?[r_offset - 3 ..], t)) break :blk false;
                    break :blk true;
                };
                if (!should_relax) {
                    symbol.flags.needs_gottp = true;
                }
            },

            .GOTPC32_TLSDESC => {
                const should_relax = is_static or (!is_dyn_lib and !symbol.flags.import);
                if (!should_relax) {
                    symbol.flags.needs_tlsdesc = true;
                }
            },

            .TPOFF32,
            .TPOFF64,
            => {
                if (is_dyn_lib) try atom.reportPicError(symbol, rel, elf_file);
            },

            .GOTOFF64 => {
                elf_file.got.flags.needs_got_base = true;
                try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file);
            },

            .DTPOFF32,
            .DTPOFF64,
            .SIZE32,
            .SIZE64,
            .TLSDESC_CALL,
            => {},

            else => try atom.reportUnhandledRelocError(rel, elf_file),
        }
    }

    fn resolveRelocAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        it: *RelocsIterator,
        code: []u8,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        const t = &elf_file.base.comp.root_mod.resolved_target.result;
        const diags = &elf_file.base.comp.link_diags;
        const r_type: elf.R_X86_64 = @fromBackingInt(@intCast(rel.info.type));
        const r_offset = std.math.cast(usize, rel.offset) orelse return error.Overflow;

        const P, const A, const S, const GOT, const G, const TP, const DTP = args;

        switch (r_type) {
            .NONE => unreachable,

            .@"64" => {
                try atom.resolveDynAbsReloc(
                    target,
                    rel,
                    dynAbsRelocAction(target, elf_file),
                    elf_file,
                    code,
                    r_offset,
                );
            },

            .PLT32 => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A - P), .little),
            .PC32 => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A - P), .little),
            .PC64 => mem.writeInt(i64, code[r_offset..][0..8], S + A - P, .little),

            .GOTPCREL => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, G + GOT + A - P), .little),
            .GOTPC32 => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, GOT + A - P), .little),
            .GOTPC64 => mem.writeInt(i64, code[r_offset..][0..8], GOT + A - P, .little),

            .GOTPCRELX => {
                if (!target.flags.import and !target.isIFunc(elf_file) and !target.isAbs(elf_file)) blk: {
                    if (x86_64.gotOperand(elf_file, S + A + 4)) |value| {
                        if (x86_64.relaxGotOperand(code[r_offset - 2 ..], null, value)) |_| return else |_| {}
                    }
                    if (math.cast(i32, S + A - P) == null) break :blk;
                    x86_64.relaxGotpcrelx(code[r_offset - 2 ..], t) catch break :blk;
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A - P), .little);
                    return;
                }
                mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, G + GOT + A - P), .little);
            },

            .REX_GOTPCRELX => {
                if (!target.flags.import and !target.isIFunc(elf_file) and !target.isAbs(elf_file)) blk: {
                    if (x86_64.gotOperand(elf_file, S + A + 4)) |value| {
                        if (x86_64.relaxGotOperand(code[r_offset - 2 ..], &code[r_offset - 3], value)) |_| return else |_| {}
                    }
                    if (math.cast(i32, S + A - P) == null) break :blk;
                    x86_64.relaxRexGotpcrelx(code[r_offset - 3 ..], t) catch break :blk;
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A - P), .little);
                    return;
                }
                mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, G + GOT + A - P), .little);
            },

            .@"32" => mem.writeInt(u32, code[r_offset..][0..4], try fit(u32, S + A), .little),
            .@"32S" => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A), .little),

            .TPOFF32 => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A - TP), .little),
            .TPOFF64 => mem.writeInt(i64, code[r_offset..][0..8], S + A - TP, .little),

            .DTPOFF32 => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S + A - DTP), .little),
            .DTPOFF64 => mem.writeInt(i64, code[r_offset..][0..8], S + A - DTP, .little),

            .TLSGD => {
                if (target.flags.has_tlsgd) {
                    const S_ = target.tlsGdAddress(elf_file);
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S_ + A - P), .little);
                } else if (target.flags.has_gottp) {
                    const S_ = target.gotTpAddress(elf_file);
                    try x86_64.relaxTlsGdToIe(atom, &.{ rel, it.next().? }, try fit(i32, S_ - P), elf_file, code, r_offset);
                } else {
                    try x86_64.relaxTlsGdToLe(
                        atom,
                        &.{ rel, it.next().? },
                        try fit(i32, S - TP),
                        elf_file,
                        code,
                        r_offset,
                    );
                }
            },

            .TLSLD => {
                if (elf_file.got.tlsld_index) |entry_index| {
                    const tlsld_entry = elf_file.got.entries.items[entry_index];
                    const S_ = tlsld_entry.address(elf_file);
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S_ + A - P), .little);
                } else {
                    try x86_64.relaxTlsLdToLe(
                        atom,
                        &.{ rel, it.next().? },
                        try fit(i32, TP - elf_file.tlsAddress()),
                        elf_file,
                        code,
                        r_offset,
                    );
                }
            },

            .GOTPC32_TLSDESC => {
                if (target.flags.has_tlsdesc) {
                    const S_ = target.tlsDescAddress(elf_file);
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S_ + A - P), .little);
                } else {
                    x86_64.relaxGotPcTlsDesc(code[r_offset - 3 ..], t) catch {
                        var err = try diags.addErrorWithNotes(1);
                        try err.addMsg("could not relax {s}", .{@tagName(r_type)});
                        err.addNote("in {f}:{s} at offset 0x{x}", .{
                            atom.file(elf_file).?.fmtPath(),
                            atom.name(elf_file),
                            rel.offset,
                        });
                        return error.RelaxFailure;
                    };
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S - TP), .little);
                }
            },

            .TLSDESC_CALL => if (!target.flags.has_tlsdesc) {
                // call -> nop
                code[r_offset..][0..2].* = .{ 0x66, 0x90 };
            },

            .GOTTPOFF => {
                if (target.flags.has_gottp) {
                    const S_ = target.gotTpAddress(elf_file);
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S_ + A - P), .little);
                } else {
                    x86_64.relaxGotTpOff(code[r_offset - 3 ..], t);
                    mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, S - TP), .little);
                }
            },

            .@"8" => mem.writeInt(u8, code[r_offset..][0..1], try fitEither(u8, S + A), .little),
            .@"16" => mem.writeInt(u16, code[r_offset..][0..2], try fitEither(u16, S + A), .little),
            .PC8 => mem.writeInt(i8, code[r_offset..][0..1], try fit(i8, S + A - P), .little),
            .PC16 => mem.writeInt(i16, code[r_offset..][0..2], try fit(i16, S + A - P), .little),
            .GOTPCREL64 => mem.writeInt(i64, code[r_offset..][0..8], G + GOT + A - P, .little),
            .GOT64 => mem.writeInt(i64, code[r_offset..][0..8], G + A, .little),
            .GOTOFF64, .PLTOFF64 => mem.writeInt(i64, code[r_offset..][0..8], S + A - GOT, .little),
            .SIZE32 => {
                const size: i64 = @intCast(target.elfSym(elf_file).size);
                mem.writeInt(u32, code[r_offset..][0..4], try fitEither(u32, size + A), .little);
            },
            .SIZE64 => {
                const size: i64 = @intCast(target.elfSym(elf_file).size);
                mem.writeInt(i64, code[r_offset..][0..8], size + A, .little);
            },

            .GOT32 => mem.writeInt(i32, code[r_offset..][0..4], try fit(i32, G + A), .little),

            else => try atom.reportUnhandledRelocError(rel, elf_file),
        }
    }

    fn resolveRelocNonAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        code: []u8,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        const r_type: elf.R_X86_64 = @fromBackingInt(@intCast(rel.info.type));

        const P, const A, const S, const GOT, _, _, const DTP = args;

        var writer: Writer = .fixed(code);

        switch (r_type) {
            .NONE => unreachable,
            .@"8" => try writer.writeInt(u8, try fitEither(u8, S + A), .little),
            .@"16" => try writer.writeInt(u16, try fitEither(u16, S + A), .little),
            .@"32" => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u32, @truncate(value), .little)
            else
                try writer.writeInt(u32, try fitEither(u32, S + A), .little),
            .@"32S" => try writer.writeInt(i32, try fit(i32, S + A), .little),
            .@"64" => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u64, value, .little)
            else
                try writer.writeInt(i64, S + A, .little),
            .DTPOFF32 => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u32, @truncate(value), .little)
            else
                try writer.writeInt(i32, try fit(i32, S + A - DTP), .little),
            .PC32, .PLT32 => try writer.writeInt(i32, try fit(i32, S + A - P), .little),
            .PC64 => try writer.writeInt(i64, S + A - P, .little),
            .DTPOFF64 => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u64, value, .little)
            else
                try writer.writeInt(i64, S + A - DTP, .little),
            .GOTOFF64 => try writer.writeInt(i64, S + A - GOT, .little),
            .GOTPC64 => try writer.writeInt(i64, GOT + A, .little),
            .SIZE32 => {
                const size = @as(i64, @intCast(target.elfSym(elf_file).size));
                try writer.writeInt(u32, try fitEither(u32, size + A), .little);
            },
            .SIZE64 => {
                const size = @as(i64, @intCast(target.elfSym(elf_file).size));
                try writer.writeInt(i64, @intCast(size + A), .little);
            },
            else => try atom.reportUnhandledRelocError(rel, elf_file),
        }
    }

    fn relaxGotpcrelx(code: []u8, t: *const std.Target) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        const old_inst = disassemble(code) orelse return error.RelaxFailure;
        if (old_inst.encoding.mnemonic == .mov) {
            // The operands stay: `mov` with 0x8b is `lea` with 0x8d.
            if (code[0] != 0x8b) return error.RelaxFailure;
            code[0] = 0x8d;
            return;
        }
        const inst: Instruction = switch (old_inst.encoding.mnemonic) {
            .call => try .new(old_inst.prefix, .call, &.{
                // TODO: hack to force imm32s in the assembler
                .{ .imm = .s(-129) },
            }, t),
            .jmp => try .new(old_inst.prefix, .jmp, &.{
                // TODO: hack to force imm32s in the assembler
                .{ .imm = .s(-129) },
            }, t),
            else => return error.RelaxFailure,
        };
        relocs_log.debug("    relaxing {f} => {f}", .{ old_inst.encoding, inst.encoding });
        const nop: Instruction = try .new(.none, .nop, &.{}, t);
        try encode(&.{ nop, inst }, code);
    }

    fn relaxRexGotpcrelx(code: []u8, t: *const std.Target) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        const old_inst = disassemble(code) orelse return error.RelaxFailure;
        switch (old_inst.encoding.mnemonic) {
            .mov => {
                const inst: Instruction = try .new(old_inst.prefix, .lea, &old_inst.ops, t);
                relocs_log.debug("    relaxing {f} => {f}", .{ old_inst.encoding, inst.encoding });
                try encode(&.{inst}, code);
            },
            else => return error.RelaxFailure,
        }
    }

    /// Replaces the operand of `test` and of arithmetic, which is the GOT entry, by the address of the
    /// symbol itself. Only for programs with a fixed address below 2 GiB. `code` starts at the opcode;
    /// `rex` is the prefix before it, if there is one.
    fn relaxGotOperand(code: []u8, rex: ?*u8, value: i32) error{RelaxFailure}!void {
        const opcode = code[0];
        const mod_rm = code[1];
        // disp32(%rip)
        if (mod_rm & 0xc7 != 0x05) return error.RelaxFailure;
        const register = (mod_rm >> 3) & 7;
        if (opcode == 0x85) {
            // test %reg, x@GOTPCREL(%rip) => test $x, %reg
            code[0] = 0xf7;
            code[1] = 0xc0 | register;
        } else if (opcode & 0xc7 == 0x03) {
            // add x@GOTPCREL(%rip), %reg => add $x, %reg, and the same for or, adc, sbb, and, sub, xor, cmp
            code[0] = 0x81;
            code[1] = 0xc0 | (opcode & 0x38) | register;
        } else return error.RelaxFailure;
        // The register moves from the `reg` field to the `rm` field.
        if (rex) |prefix| prefix.* = (prefix.* & ~@as(u8, 0b101)) | ((prefix.* & 0b100) >> 2);
        mem.writeInt(i32, code[2..6], value, .little);
    }

    /// The value for `relaxGotOperand`.
    fn gotOperand(elf_file: *Elf, address_: i64) ?i32 {
        if (elf_file.isEffectivelyDynLib() or elf_file.base.comp.config.pie) return null;
        return math.cast(i32, address_);
    }

    fn relaxTlsGdToIe(
        self: Atom,
        rels: []const elf.Elf64.Rela,
        value: i32,
        elf_file: *Elf,
        code: []u8,
        r_offset: usize,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        assert(rels.len == 2);
        const diags = &elf_file.base.comp.link_diags;
        const rel: elf.R_X86_64 = @fromBackingInt(@intCast(rels[1].info.type));
        switch (rel) {
            .PC32,
            .PLT32,
            .GOTPCREL,
            .GOTPCRELX,
            => {
                var insts = [_]u8{
                    0x64, 0x48, 0x8b, 0x04, 0x25, 0, 0, 0, 0, // movq %fs:0,%rax
                    0x48, 0x03, 0x05, 0, 0, 0, 0, // add foo@gottpoff(%rip), %rax
                };
                std.mem.writeInt(i32, insts[12..][0..4], value - 12, .little);
                @memcpy(code[r_offset - 4 ..][0..insts.len], &insts);
            },

            else => {
                var err = try diags.addErrorWithNotes(1);
                try err.addMsg("TODO: rewrite {f} when followed by {f}", .{
                    relocation.fmtRelocType(rels[0].info.type, .x86_64),
                    relocation.fmtRelocType(rels[1].info.type, .x86_64),
                });
                err.addNote("in {f}:{s} at offset 0x{x}", .{
                    self.file(elf_file).?.fmtPath(),
                    self.name(elf_file),
                    rels[0].offset,
                });
                return error.RelaxFailure;
            },
        }
    }

    fn relaxTlsLdToLe(
        self: Atom,
        rels: []const elf.Elf64.Rela,
        value: i32,
        elf_file: *Elf,
        code: []u8,
        r_offset: usize,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        assert(rels.len == 2);
        const diags = &elf_file.base.comp.link_diags;
        const rel: elf.R_X86_64 = @fromBackingInt(@intCast(rels[1].info.type));
        switch (rel) {
            .PC32,
            .PLT32,
            => {
                var insts = [_]u8{
                    0x31, 0xc0, // xor %eax, %eax
                    0x64, 0x48, 0x8b, 0, // mov %fs:(%rax), %rax
                    0x48, 0x2d, 0, 0, 0, 0, // sub $tls_size, %rax
                };
                std.mem.writeInt(i32, insts[8..][0..4], value, .little);
                @memcpy(code[r_offset - 3 ..][0..insts.len], &insts);
            },

            .GOTPCREL,
            .GOTPCRELX,
            => {
                var insts = [_]u8{
                    0x31, 0xc0, // xor %eax, %eax
                    0x64, 0x48, 0x8b, 0, // mov %fs:(%rax), %rax
                    0x48, 0x2d, 0, 0, 0, 0, // sub $tls_size, %rax
                    0x90, // nop
                };
                std.mem.writeInt(i32, insts[8..][0..4], value, .little);
                @memcpy(code[r_offset - 3 ..][0..insts.len], &insts);
            },

            else => {
                var err = try diags.addErrorWithNotes(1);
                try err.addMsg("TODO: rewrite {f} when followed by {f}", .{
                    relocation.fmtRelocType(rels[0].info.type, .x86_64),
                    relocation.fmtRelocType(rels[1].info.type, .x86_64),
                });
                err.addNote("in {f}:{s} at offset 0x{x}", .{
                    self.file(elf_file).?.fmtPath(),
                    self.name(elf_file),
                    rels[0].offset,
                });
                return error.RelaxFailure;
            },
        }
    }

    /// add x@GOTTPOFF(%rip), %reg
    fn isGotTpAdd(code: []const u8) bool {
        return code[0] & 0xf8 == 0x48 and code[1] == 0x03 and code[2] & 0xc7 == 0x05;
    }

    test relaxGotOperand {
        // addq x@GOTPCREL(%rip), %r9 => addq $0x1234, %r9
        var code = [_]u8{ 0x4c, 0x03, 0x0d, 0, 0, 0, 0 };
        try std.testing.expect(isGotTpAdd(&code));
        try relaxGotOperand(code[1..], &code[0], 0x1234);
        try std.testing.expectEqualSlices(u8, &.{ 0x49, 0x81, 0xc1, 0x34, 0x12, 0, 0 }, &code);
        // cmpl x@GOTPCREL(%rip), %ebx => cmpl $1, %ebx
        var compare = [_]u8{ 0x3b, 0x1d, 0, 0, 0, 0 };
        try relaxGotOperand(&compare, null, 1);
        try std.testing.expectEqualSlices(u8, &.{ 0x81, 0xfb, 1, 0, 0, 0 }, &compare);
        // testq %rax, x@GOTPCREL(%rip) => testq $1, %rax
        var test_code = [_]u8{ 0x48, 0x85, 0x05, 0, 0, 0, 0 };
        try relaxGotOperand(test_code[1..], &test_code[0], 1);
        try std.testing.expectEqualSlices(u8, &.{ 0x48, 0xf7, 0xc0, 1, 0, 0, 0 }, &test_code);
        // A load is no operand.
        var load = [_]u8{ 0x8b, 0x05, 0, 0, 0, 0 };
        try std.testing.expectError(error.RelaxFailure, relaxGotOperand(&load, null, 1));
    }

    fn canRelaxGotTpOff(code: []const u8, t: *const std.Target) bool {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        if (isGotTpAdd(code)) return true;
        const old_inst = disassemble(code) orelse return false;
        switch (old_inst.encoding.mnemonic) {
            .mov => {
                const inst = Instruction.new(old_inst.prefix, .mov, &.{
                    old_inst.ops[0],
                    // TODO: hack to force imm32s in the assembler
                    .{ .imm = .s(-129) },
                }, t) catch return false;
                var trash: Writer.Discarding = .init(&.{});
                inst.encode(&trash.writer, .{}) catch return false;
                return true;
            },
            else => return false,
        }
    }

    fn relaxGotTpOff(code: []u8, t: *const std.Target) void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        if (isGotTpAdd(code)) return relaxGotOperand(code[1..], &code[0], 0) catch unreachable;
        const old_inst = disassemble(code).?;
        switch (old_inst.encoding.mnemonic) {
            .mov => {
                const inst = Instruction.new(old_inst.prefix, .mov, &.{
                    old_inst.ops[0],
                    // TODO: hack to force imm32s in the assembler
                    .{ .imm = .s(-129) },
                }, t) catch unreachable;
                relocs_log.debug("    relaxing {f} => {f}", .{ old_inst.encoding, inst.encoding });
                encode(&.{inst}, code) catch unreachable;
            },
            else => unreachable,
        }
    }

    fn relaxGotPcTlsDesc(code: []u8, target: *const std.Target) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        const old_inst = disassemble(code) orelse return error.RelaxFailure;
        switch (old_inst.encoding.mnemonic) {
            .lea => {
                const inst: Instruction = try .new(old_inst.prefix, .mov, &.{
                    old_inst.ops[0],
                    // TODO: hack to force imm32s in the assembler
                    .{ .imm = .s(-129) },
                }, target);
                relocs_log.debug("    relaxing {f} => {f}", .{ old_inst.encoding, inst.encoding });
                try encode(&.{inst}, code);
            },
            else => return error.RelaxFailure,
        }
    }

    fn relaxTlsGdToLe(
        self: Atom,
        rels: []const elf.Elf64.Rela,
        value: i32,
        elf_file: *Elf,
        code: []u8,
        r_offset: usize,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
        assert(rels.len == 2);
        const diags = &elf_file.base.comp.link_diags;
        const rel: elf.R_X86_64 = @fromBackingInt(@intCast(rels[1].info.type));
        switch (rel) {
            .PC32,
            .PLT32,
            .GOTPCREL,
            .GOTPCRELX,
            => {
                var insts = [_]u8{
                    0x64, 0x48, 0x8b, 0x04, 0x25, 0, 0, 0, 0, // movq %fs:0,%rax
                    0x48, 0x81, 0xc0, 0, 0, 0, 0, // add $tp_offset, %rax
                };
                std.mem.writeInt(i32, insts[12..][0..4], value, .little);
                @memcpy(code[r_offset - 4 ..][0..insts.len], &insts);
                relocs_log.debug("    relaxing {f} and {f}", .{
                    relocation.fmtRelocType(rels[0].info.type, .x86_64),
                    relocation.fmtRelocType(rels[1].info.type, .x86_64),
                });
            },

            else => {
                var err = try diags.addErrorWithNotes(1);
                try err.addMsg("fatal linker error: rewrite {f} when followed by {f}", .{
                    relocation.fmtRelocType(rels[0].info.type, .x86_64),
                    relocation.fmtRelocType(rels[1].info.type, .x86_64),
                });
                err.addNote("in {f}:{s} at offset 0x{x}", .{
                    self.file(elf_file).?.fmtPath(),
                    self.name(elf_file),
                    rels[0].offset,
                });
                return error.RelaxFailure;
            },
        }
    }

    fn disassemble(code: []const u8) ?Instruction {
        var disas = Disassembler.init(code);
        const inst = disas.next() catch return null;
        return inst;
    }

    fn encode(insts: []const Instruction, code: []u8) !void {
        var writer: Writer = .fixed(code);
        for (insts) |inst| try inst.encode(&writer, .{});
    }

    const bits = @import("../../codegen/x86_64/bits.sig");
    const encoder = @import("../../codegen/x86_64/encoder.sig");
    const Disassembler = @import("../../codegen/x86_64/Disassembler.sig");
    const Immediate = Instruction.Immediate;
    const Instruction = encoder.Instruction;
};

const aarch64 = struct {
    fn scanReloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        symbol: *Symbol,
        code: ?[]const u8,
        it: *RelocsIterator,
    ) !void {
        _ = code;
        _ = it;
        dev.checkAny(&.{ .llvm_backend, .aarch64_backend });

        const r_type: elf.R_AARCH64 = @fromBackingInt(@intCast(rel.info.type));
        const is_dyn_lib = elf_file.isEffectivelyDynLib();

        switch (r_type) {
            .ABS64 => {
                try atom.scanReloc(symbol, rel, dynAbsRelocAction(symbol, elf_file), elf_file);
            },
            .ADR_PREL_PG_HI21 => {
                try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file);
            },
            .ADR_GOT_PAGE => {
                // TODO: relax if possible
                symbol.flags.needs_got = true;
            },
            .LD64_GOT_LO12_NC,
            .LD64_GOTPAGE_LO15,
            => {
                symbol.flags.needs_got = true;
            },
            .CALL26,
            .JUMP26,
            .CONDBR19,
            => {
                if (symbol.flags.import) {
                    symbol.flags.needs_plt = true;
                }
            },
            .TLSLE_ADD_TPREL_HI12,
            .TLSLE_ADD_TPREL_LO12_NC,
            => {
                if (is_dyn_lib) try atom.reportPicError(symbol, rel, elf_file);
            },
            .TLSIE_ADR_GOTTPREL_PAGE21,
            .TLSIE_LD64_GOTTPREL_LO12_NC,
            => {
                symbol.flags.needs_gottp = true;
            },
            .TLSGD_ADR_PAGE21,
            .TLSGD_ADD_LO12_NC,
            => {
                symbol.flags.needs_tlsgd = true;
            },
            .TLSDESC_ADR_PAGE21,
            .TLSDESC_LD64_LO12,
            .TLSDESC_ADD_LO12,
            .TLSDESC_CALL,
            => {
                const should_relax = elf_file.base.isStatic() or (!is_dyn_lib and !symbol.flags.import);
                if (!should_relax) {
                    symbol.flags.needs_tlsdesc = true;
                }
            },
            .PREL32,
            .PREL64,
            .ADR_PREL_LO21,
            => {
                try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file);
            },
            .ADD_ABS_LO12_NC,
            .LDST128_ABS_LO12_NC,
            .LDST16_ABS_LO12_NC,
            .LDST32_ABS_LO12_NC,
            .LDST64_ABS_LO12_NC,
            .LDST8_ABS_LO12_NC,
            => {},
            else => switch (more.scan(r_type)) {
                .unknown => try atom.reportUnhandledRelocError(rel, elf_file),
                .none => {},
                .absolute => try atom.scanReloc(symbol, rel, absRelocAction(symbol, elf_file), elf_file),
                .pc_relative => try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file),
                .got => symbol.flags.needs_got = true,
                .plt => if (symbol.flags.import) {
                    symbol.flags.needs_plt = true;
                },
                .local_exec => if (is_dyn_lib) try atom.reportPicError(symbol, rel, elf_file),
                .local_dynamic => elf_file.got.flags.needs_tlsld = true,
            },
        }
    }

    fn resolveRelocAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        it: *RelocsIterator,
        code_buffer: []u8,
    ) (error{ UnexpectedRemainder, DivisionByZero } || RelocError)!void {
        _ = it;
        dev.checkAny(&.{ .llvm_backend, .aarch64_backend });

        const diags = &elf_file.base.comp.link_diags;
        const r_type: elf.R_AARCH64 = @fromBackingInt(@intCast(rel.info.type));
        const r_offset = std.math.cast(usize, rel.offset) orelse return error.Overflow;
        const code = code_buffer[r_offset..][0..4];
        const file_ptr = atom.file(elf_file).?;

        const P, const A, const target_address, const GOT, const G, const TP, const DTP = args;
        // Code that is far from address zero cannot reach it. References to undefined weak symbols
        // that are relative to the instruction give the place itself instead, and branches do
        // nothing.
        const S = switch (r_type) {
            .CALL26,
            .JUMP26,
            .CONDBR19,
            .TSTBR14,
            => if (isUndefinedWeak(target, elf_file)) P - A + 4 else target_address,
            .ADR_PREL_LO21,
            .ADR_PREL_PG_HI21,
            .ADR_PREL_PG_HI21_NC,
            .LD_PREL_LO19,
            => if (isUndefinedWeak(target, elf_file)) P - A else target_address,
            else => target_address,
        };

        switch (r_type) {
            .NONE => unreachable,
            .ABS64 => {
                try atom.resolveDynAbsReloc(
                    target,
                    rel,
                    dynAbsRelocAction(target, elf_file),
                    elf_file,
                    code_buffer,
                    r_offset,
                );
            },
            .CALL26,
            .JUMP26,
            => {
                const disp: i28 = math.cast(i28, S + A - P) orelse blk: {
                    // A thunk is for a symbol, not for a place near it.
                    if (file_ptr != .object or A != 0) return error.Overflow;
                    const target_index = file_ptr.resolveSymbol(rel.info.sym, elf_file);
                    const S_ = atom.thunkAddress(elf_file, target_index) orelse return error.Overflow;
                    break :blk math.cast(i28, S_ + A - P) orelse return error.Overflow;
                };
                if (disp & 3 != 0) return error.UnexpectedRemainder;
                util.writeBranchImm(disp, code);
            },
            .CONDBR19 => {
                const value = math.cast(i21, S + A - P) orelse return error.Overflow;
                if (value & 3 != 0) return error.UnexpectedRemainder;
                util.writeCondBrImm(value, code);
            },
            .PREL32 => {
                const value = math.cast(i32, S + A - P) orelse return error.Overflow;
                mem.writeInt(u32, code, @bitCast(value), .little);
            },
            .PREL64 => {
                const value = S + A - P;
                mem.writeInt(u64, code_buffer[r_offset..][0..8], @bitCast(value), .little);
            },
            .ADR_PREL_LO21 => {
                const value = math.cast(i21, S + A - P) orelse return error.Overflow;
                util.writeAdrInst(value, code);
            },
            .ADR_PREL_PG_HI21 => {
                // TODO: check for relaxation of ADRP+ADD
                util.writeAdrInst(try util.calcNumberOfPages(P, S + A), code);
            },
            .ADR_GOT_PAGE => if (target.flags.has_got) {
                util.writeAdrInst(try util.calcNumberOfPages(P, G + GOT + A), code);
            } else {
                // TODO: relax
                var err = try diags.addErrorWithNotes(1);
                try err.addMsg("TODO: relax ADR_GOT_PAGE", .{});
                err.addNote("in {f}:{s} at offset 0x{x}", .{
                    atom.file(elf_file).?.fmtPath(),
                    atom.name(elf_file),
                    r_offset,
                });
            },
            .LD64_GOT_LO12_NC => {
                assert(target.flags.has_got);
                const taddr = @as(u64, @bitCast(G + GOT + A));
                util.writeLoadStoreRegInst(try math.divExact(u12, @truncate(taddr), 8), code);
            },
            .ADD_ABS_LO12_NC => {
                const taddr = @as(u64, @bitCast(S + A));
                util.writeAddImmInst(@truncate(taddr), code);
            },
            .LDST8_ABS_LO12_NC,
            .LDST16_ABS_LO12_NC,
            .LDST32_ABS_LO12_NC,
            .LDST64_ABS_LO12_NC,
            .LDST128_ABS_LO12_NC,
            => {
                // TODO: NC means no overflow check
                const taddr = @as(u64, @bitCast(S + A));
                const off: u12 = switch (r_type) {
                    .LDST8_ABS_LO12_NC => @truncate(taddr),
                    .LDST16_ABS_LO12_NC => try math.divExact(u12, @truncate(taddr), 2),
                    .LDST32_ABS_LO12_NC => try math.divExact(u12, @truncate(taddr), 4),
                    .LDST64_ABS_LO12_NC => try math.divExact(u12, @truncate(taddr), 8),
                    .LDST128_ABS_LO12_NC => try math.divExact(u12, @truncate(taddr), 16),
                    else => unreachable,
                };
                util.writeLoadStoreRegInst(off, code);
            },
            .TLSLE_ADD_TPREL_HI12 => {
                const value = math.cast(i12, (S + A - TP) >> 12) orelse
                    return error.Overflow;
                util.writeAddImmInst(@bitCast(value), code);
            },
            .TLSLE_ADD_TPREL_LO12_NC => {
                const value: i12 = @truncate(S + A - TP);
                util.writeAddImmInst(@bitCast(value), code);
            },
            .TLSIE_ADR_GOTTPREL_PAGE21 => {
                const S_ = target.gotTpAddress(elf_file);
                relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                util.writeAdrInst(try util.calcNumberOfPages(P, S_ + A), code);
            },
            .TLSIE_LD64_GOTTPREL_LO12_NC => {
                const S_ = target.gotTpAddress(elf_file);
                relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                const off: u12 = try math.divExact(u12, @truncate(@as(u64, @bitCast(S_ + A))), 8);
                util.writeLoadStoreRegInst(off, code);
            },
            .TLSGD_ADR_PAGE21 => {
                const S_ = target.tlsGdAddress(elf_file);
                relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                util.writeAdrInst(try util.calcNumberOfPages(P, S_ + A), code);
            },
            .TLSGD_ADD_LO12_NC => {
                const S_ = target.tlsGdAddress(elf_file);
                relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                const off: u12 = @truncate(@as(u64, @bitCast(S_ + A)));
                util.writeAddImmInst(off, code);
            },
            .TLSDESC_ADR_PAGE21 => {
                if (target.flags.has_tlsdesc) {
                    const S_ = target.tlsDescAddress(elf_file);
                    relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                    util.writeAdrInst(try util.calcNumberOfPages(P, S_ + A), code);
                } else {
                    relocs_log.debug("      relaxing adrp => nop", .{});
                    util.encoding.Instruction.nop().write(code);
                }
            },
            .TLSDESC_LD64_LO12 => {
                if (target.flags.has_tlsdesc) {
                    const S_ = target.tlsDescAddress(elf_file);
                    relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                    const off: u12 = try math.divExact(u12, @truncate(@as(u64, @bitCast(S_ + A))), 8);
                    util.writeLoadStoreRegInst(off, code);
                } else {
                    relocs_log.debug("      relaxing ldr => nop", .{});
                    util.encoding.Instruction.nop().write(code);
                }
            },
            .TLSDESC_ADD_LO12 => {
                if (target.flags.has_tlsdesc) {
                    const S_ = target.tlsDescAddress(elf_file);
                    relocs_log.debug("      [{x} => {x}]", .{ P, S_ + A });
                    const off: u12 = @truncate(@as(u64, @bitCast(S_ + A)));
                    util.writeAddImmInst(off, code);
                } else {
                    relocs_log.debug("      relaxing add => movz(x0, {x})", .{S + A - TP});
                    const value: u16 = @bitCast(math.cast(i16, (S + A - TP) >> 16) orelse return error.Overflow);
                    util.encoding.Instruction.movz(.x0, value, .{ .lsl = .@"16" }).write(code);
                }
            },
            .TLSDESC_CALL => if (!target.flags.has_tlsdesc) {
                relocs_log.debug("      relaxing br => movk(x0, {x})", .{S + A - TP});
                const value: u16 = @bitCast(@as(i16, @truncate(S + A - TP)));
                util.encoding.Instruction.movk(.x0, value, .{}).write(code);
            },
            .LD64_GOTPAGE_LO15 => try more.apply(r_type, .{
                .absolute = S + A,
                .relative = S + A - P,
                .got_entry = G + GOT + A,
                .got = GOT,
                .P = P,
                .tp_relative = S + A - TP,
                .dtp_relative = S + A - DTP,
            }, code_buffer[r_offset..]),
            else => if (more.scan(r_type) == .unknown)
                try atom.reportUnhandledRelocError(rel, elf_file)
            else
                try more.apply(r_type, .{
                    .absolute = S + A,
                    .relative = S + A - P,
                    .got_entry = G + GOT + A,
                    .got = GOT,
                    .P = P,
                    .tp_relative = S + A - TP,
                    .dtp_relative = S + A - DTP,
                    .module = if (elf_file.got.tlsld_index) |index|
                        elf_file.got.entries.items[index].address(elf_file)
                    else
                        0,
                }, code_buffer[r_offset..]),
        }
    }

    fn resolveRelocNonAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        code: []u8,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .aarch64_backend });
        const r_type: elf.R_AARCH64 = @fromBackingInt(@intCast(rel.info.type));

        const P, const A, const S, _, _, _, const DTP = args;

        var writer: Writer = .fixed(code);
        switch (r_type) {
            .NONE => unreachable,
            .ABS32 => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u32, @truncate(value), .little)
            else
                try writer.writeInt(u32, try fitEither(u32, S + A), .little),
            .PREL32 => try writer.writeInt(i32, try fit(i32, S + A - P), .little),
            .PREL64 => try writer.writeInt(i64, S + A - P, .little),
            .TLS_DTPREL => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u64, value, .little)
            else
                try writer.writeInt(i64, S + A - DTP, .little),
            .ABS64 => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                try writer.writeInt(u64, value, .little)
            else
                try writer.writeInt(i64, S + A, .little),
            else => try atom.reportUnhandledRelocError(rel, elf_file),
        }
    }

    const util = @import("../aarch64.sig");
    const more = @import("aarch64_relocs.sig");
};

/// 32-bit processors: x86 and ARM.
const small = struct {
    fn scanReloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        symbol: *Symbol,
        it: *RelocsIterator,
    ) !void {
        const is_x86 = elf_file.getTarget().cpu.arch == .x86;
        const kind = if (is_x86)
            x86.scan(@fromBackingInt(@intCast(rel.info.type)))
        else
            arm.scan(@fromBackingInt(@intCast(rel.info.type)));
        const is_dyn_lib = elf_file.isEffectivelyDynLib();
        // The offset of a thread local from the thread pointer is known.
        const is_local_exec = elf_file.base.isStatic() or (!is_dyn_lib and !symbol.flags.import);
        switch (kind) {
            // These count from the table.
            .got,
            .got_base,
            .got_offset,
            .tls_general_dynamic,
            .tls_local_dynamic,
            .tls_initial_exec,
            .tls_descriptor,
            => elf_file.got.flags.needs_got_base = true,
            else => {},
        }

        switch (kind) {
            .unknown => try atom.reportUnhandledRelocError(rel, elf_file),
            .none, .got_base => {},
            .pointer => try atom.scanReloc(symbol, rel, dynAbsRelocAction(symbol, elf_file), elf_file),
            .absolute => try atom.scanReloc(symbol, rel, absRelocAction(symbol, elf_file), elf_file),
            .pc_relative, .got_offset => try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file),
            .got => symbol.flags.needs_got = true,
            .plt => if (symbol.flags.import) {
                symbol.flags.needs_plt = true;
            },
            .tls_general_dynamic => if (is_x86 and is_local_exec) {
                // The next relocation is on the call that goes away.
                it.skip(1);
            } else if (is_x86 and !is_dyn_lib) {
                symbol.flags.needs_gottp = true;
                it.skip(1);
            } else {
                symbol.flags.needs_tlsgd = true;
            },
            .tls_local_dynamic => if (is_x86 and !is_dyn_lib) {
                it.skip(1);
            } else {
                elf_file.got.flags.needs_tlsld = true;
            },
            .tls_initial_exec => symbol.flags.needs_gottp = true,
            .tls_initial_exec_absolute => {
                symbol.flags.needs_gottp = true;
                if (outputType(elf_file) != 2) try atom.reportPicError(symbol, rel, elf_file);
            },
            .tls_local_exec => if (is_dyn_lib) try atom.reportPicError(symbol, rel, elf_file),
            .tls_descriptor => if (!is_local_exec) {
                symbol.flags.needs_tlsdesc = true;
            },
        }
    }

    fn values(elf_file: *Elf, target: *const Symbol, args: ResolveArgs) x86.Values {
        const P, const A, const S, const GOT, const G, const TP, const DTP = args;
        return .{
            .S = S,
            .A = A,
            .P = P,
            .GOT = GOT,
            .got_entry = G + GOT,
            .TP = TP,
            .DTP = DTP,
            .size = @intCast(target.elfSym(elf_file).size),
        };
    }

    fn resolveRelocAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        it: *RelocsIterator,
        code: []u8,
    ) (arm.Error || RelocError)!void {
        const at = math.cast(usize, rel.offset) orelse return error.Overflow;
        const v = values(elf_file, target, args);
        if (elf_file.getTarget().cpu.arch == .x86) {
            const r_type: elf.R_386 = @fromBackingInt(@intCast(rel.info.type));
            if (x86.scan(r_type) == .unknown) return atom.reportUnhandledRelocError(rel, elf_file);
            return resolveX86(atom, elf_file, rel, r_type, target, v, it, code, at);
        }
        const r_type: elf.R_ARM = @fromBackingInt(@intCast(rel.info.type));
        if (arm.scan(r_type) == .unknown) return atom.reportUnhandledRelocError(rel, elf_file);
        return resolveArm(atom, elf_file, rel, r_type, target, v, code, at);
    }

    fn resolveX86(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        r_type: elf.R_386,
        target: *const Symbol,
        v: x86.Values,
        it: *RelocsIterator,
        code: []u8,
        at: usize,
    ) RelocError!void {
        switch (r_type) {
            .@"32" => try atom.resolveDynAbsReloc(target, rel, dynAbsRelocAction(target, elf_file), elf_file, code, at),
            .GOT32, .GOT32X => {
                if (r_type == .GOT32X and
                    !target.flags.import and
                    !target.isIFunc(elf_file) and
                    !target.isAbs(elf_file) and
                    !isUndefinedWeak(target, elf_file) and
                    x86.relaxGot(v, code, at)) return;
                // Without a register the instruction has the address of the entry in it.
                if (outputType(elf_file) != 2 and !x86.hasBase(code, at)) return atom.reportPicError(target, rel, elf_file);
                try x86.apply(r_type, v, code, at);
            },
            .TLS_GD => if (target.flags.has_tlsgd) {
                try put(code, at, target.tlsGdAddress(elf_file) + v.A - v.GOT);
            } else {
                _ = it.next();
                if (target.flags.has_gottp)
                    try x86.relaxGdToIe(code, at, target.gotTpAddress(elf_file) - v.GOT)
                else
                    try x86.relaxGdToLe(code, at, v.S - v.TP);
            },
            .TLS_LDM => if (elf_file.got.tlsld_index) |index| {
                try put(code, at, elf_file.got.entries.items[index].address(elf_file) + v.A - v.GOT);
            } else {
                _ = it.next();
                try x86.relaxLdToLe(code, at, v.TP - elf_file.tlsAddress());
            },
            .TLS_GOTIE, .TLS_IE => {
                var with_entry = v;
                with_entry.got_entry = target.gotTpAddress(elf_file);
                try x86.apply(r_type, with_entry, code, at);
            },
            .TLS_GOTDESC => if (target.flags.has_tlsdesc)
                try put(code, at, target.tlsDescAddress(elf_file) + v.A - v.GOT)
            else
                try x86.relaxDescToLe(code, at, v.S + v.A - v.TP),
            .TLS_DESC_CALL => if (!target.flags.has_tlsdesc) try x86.relaxDescCall(code, at),
            else => try x86.apply(r_type, v, code, at),
        }
    }

    fn resolveArm(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        r_type: elf.R_ARM,
        target: *const Symbol,
        v: arm.Values,
        code: []u8,
        at: usize,
    ) (arm.Error || RelocError)!void {
        const nowhere = isUndefinedWeak(target, elf_file);
        var with_entry = v;
        switch (r_type) {
            .ABS32, .TARGET1 => return atom.resolveDynAbsReloc(
                target,
                rel,
                dynAbsRelocAction(target, elf_file),
                elf_file,
                code,
                at,
            ),
            .TLS_GD32 => with_entry.got_entry = target.tlsGdAddress(elf_file),
            .TLS_LDM32 => with_entry.got_entry = elf_file.got.entries.items[elf_file.got.tlsld_index.?].address(elf_file),
            .TLS_IE32 => with_entry.got_entry = target.gotTpAddress(elf_file),
            else => if (arm.scan(r_type) == .plt and !nowhere) {
                with_entry.S = armTarget(target, elf_file, arm.fromThumb(r_type));
                if (!arm.reaches(r_type, with_entry.S + v.A, v.P)) {
                    // A thunk is for a symbol, not for a place near it.
                    if (v.A != arm.branchAddend(r_type)) return error.Overflow;
                    const symbol_ref = atom.file(elf_file).?.resolveSymbol(rel.info.sym, elf_file);
                    with_entry.S = arm.Thunk.of(elf_file.getTarget()).entry(
                        atom.thunkAddress(elf_file, symbol_ref) orelse return error.Overflow,
                        arm.fromThumb(r_type),
                    );
                }
            },
        }
        return arm.apply(r_type, with_entry, code, at, nowhere);
    }

    fn resolveRelocNonAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        code: []u8,
        at: usize,
    ) !void {
        const v = values(elf_file, target, args);
        const tombstone = atom.debugTombstoneValue(target.*, elf_file);
        if (elf_file.getTarget().cpu.arch == .x86) {
            const r_type: elf.R_386 = @fromBackingInt(@intCast(rel.info.type));
            return switch (r_type) {
                .@"32", .TLS_LDO_32 => if (tombstone) |value|
                    put(code, at, @bitCast(value))
                else
                    x86.apply(r_type, v, code, at),
                .@"16", .@"8", .PC32, .PC16, .PC8, .GOTPC, .GOTOFF, .SIZE32 => x86.apply(r_type, v, code, at),
                else => atom.reportUnhandledRelocError(rel, elf_file),
            };
        }
        const r_type: elf.R_ARM = @fromBackingInt(@intCast(rel.info.type));
        return switch (r_type) {
            .ABS32, .TLS_LDO32 => if (tombstone) |value|
                put(code, at, @bitCast(value))
            else
                arm.apply(r_type, v, code, at, false),
            .ABS32_NOI, .ABS16, .ABS8, .REL32, .REL32_NOI, .PREL31 => arm.apply(r_type, v, code, at, false),
            else => atom.reportUnhandledRelocError(rel, elf_file),
        };
    }

    fn put(code: []u8, at: usize, value: i64) error{Overflow}!void {
        if (at > code.len or code.len - at < 4) return error.Overflow;
        mem.writeInt(u32, code[at..][0..4], @truncate(@as(u64, @bitCast(value))), .little);
    }

    const x86 = @import("x86.sig");
};

/// The target of a branch on ARM, with the lowest bit set if it is Thumb code. Only functions say so;
/// a branch to another symbol does not change the instruction set.
pub fn armTarget(target: *const Symbol, elf_file: *Elf, from_thumb: bool) i64 {
    const address_ = target.address(.{}, elf_file);
    if (target.flags.has_plt or target.type(elf_file) == elf.STT.FUNC) return address_;
    return if (from_thumb) address_ | 1 else address_;
}

const arm = @import("arm.sig");

const riscv = struct {
    fn scanReloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        symbol: *Symbol,
        code: ?[]const u8,
        it: *RelocsIterator,
    ) !void {
        _ = code;
        _ = it;
        dev.checkAny(&.{ .llvm_backend, .riscv64_backend });

        const r_type: elf.R_RISCV = @fromBackingInt(@intCast(rel.info.type));

        switch (r_type) {
            .@"32" => try atom.scanReloc(symbol, rel, if (elf_file.ptr_width == .p32)
                dynAbsRelocAction(symbol, elf_file)
            else
                absRelocAction(symbol, elf_file), elf_file),
            .@"64" => if (elf_file.ptr_width == .p32)
                try atom.reportUnhandledRelocError(rel, elf_file)
            else
                try atom.scanReloc(symbol, rel, dynAbsRelocAction(symbol, elf_file), elf_file),
            .HI20 => try atom.scanReloc(symbol, rel, absRelocAction(symbol, elf_file), elf_file),

            .CALL_PLT => if (symbol.flags.import) {
                symbol.flags.needs_plt = true;
            },
            .GOT_HI20 => symbol.flags.needs_got = true,
            .PCREL_HI20 => try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file),

            .TPREL_HI20,
            .TPREL_LO12_I,
            .TPREL_LO12_S,
            .TPREL_ADD,
            => if (elf_file.isEffectivelyDynLib()) try atom.reportPicError(symbol, rel, elf_file),

            .PCREL_LO12_I,
            .PCREL_LO12_S,
            .LO12_I,
            .LO12_S,
            .ADD32,
            .SUB32,

            .SUB_ULEB128,
            .SET_ULEB128,
            => {},

            else => switch (more.scan(r_type)) {
                .unknown => try atom.reportUnhandledRelocError(rel, elf_file),
                .none => {},
                .absolute => try atom.scanReloc(symbol, rel, absRelocAction(symbol, elf_file), elf_file),
                .pc_relative => try atom.scanReloc(symbol, rel, pcRelocAction(symbol, elf_file), elf_file),
                .got => symbol.flags.needs_got = true,
                .plt => if (symbol.flags.import) {
                    symbol.flags.needs_plt = true;
                },
                .initial_exec => symbol.flags.needs_gottp = true,
                .general_dynamic => symbol.flags.needs_tlsgd = true,
                .descriptor => if (elf_file.isEffectivelyDynLib() or symbol.flags.import) {
                    symbol.flags.needs_tlsdesc = true;
                },
            },
        }
    }

    fn resolveRelocAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        it: *RelocsIterator,
        code: []u8,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .riscv64_backend });
        const diags = &elf_file.base.comp.link_diags;
        const r_type: elf.R_RISCV = @fromBackingInt(@intCast(rel.info.type));
        const r_offset = std.math.cast(usize, rel.offset) orelse return error.Overflow;

        const P, const A, const S, const GOT, const G, const TP, const DTP = args;
        _ = DTP;

        const is_small = elf_file.ptr_width == .p32;
        switch (r_type) {
            .NONE => unreachable,

            .@"32" => if (is_small)
                try atom.resolveDynAbsReloc(target, rel, dynAbsRelocAction(target, elf_file), elf_file, code, r_offset)
            else
                mem.writeInt(u32, code[r_offset..][0..4], try fitEither(u32, S + A), .little),

            .@"64" => {
                try atom.resolveDynAbsReloc(
                    target,
                    rel,
                    dynAbsRelocAction(target, elf_file),
                    elf_file,
                    code,
                    r_offset,
                );
            },

            .ADD32 => riscv_util.writeAddend(i32, .add, code[r_offset..][0..4], S + A),
            .SUB32 => riscv_util.writeAddend(i32, .sub, code[r_offset..][0..4], S + A),

            .HI20 => {
                const value: u32 = @bitCast(try distance(is_small, S + A));
                riscv_util.writeInstU(code[r_offset..][0..4], value);
            },

            .GOT_HI20 => {
                assert(target.flags.has_got);
                const disp: u32 = @bitCast(try distance(is_small, G + GOT + A - P));
                riscv_util.writeInstU(code[r_offset..][0..4], disp);
            },

            .CALL_PLT => {
                // TODO: relax
                const disp: u32 = @bitCast(try distance(is_small, S + A - P));
                riscv_util.writeInstU(code[r_offset..][0..4], disp); // auipc
                riscv_util.writeInstI(code[r_offset + 4 ..][0..4], disp); // jalr
            },

            .PCREL_HI20 => {
                const disp: u32 = @bitCast(try distance(is_small, S + A - P));
                riscv_util.writeInstU(code[r_offset..][0..4], disp);
            },

            .PCREL_LO12_I,
            .PCREL_LO12_S,
            => {
                // The symbol is at the instruction with the high bits, and the addend says nothing.
                const file_ptr = atom.file(elf_file).?;
                const atom_addr = atom.address(elf_file);
                const pair = findHi20(it.relocs, S - atom_addr) orelse {
                    var err = try diags.addErrorWithNotes(1);
                    try err.addMsg("relocation {s} without the relocation for the high bits", .{@tagName(r_type)});
                    err.addNote("in {f}:{s} at offset 0x{x}", .{
                        atom.file(elf_file).?.fmtPath(),
                        atom.name(elf_file),
                        rel.offset,
                    });
                    return error.RelocFailure;
                };
                const target_ref_ = file_ptr.resolveSymbol(pair.info.sym, elf_file);
                const target_ = elf_file.symbol(target_ref_).?;
                const S_ = target_.address(.{}, elf_file);
                const A_ = pair.addend;
                const P_ = atom_addr + @as(i64, @intCast(pair.offset));
                const G_ = target_.gotAddress(elf_file) - GOT;
                const disp = switch (@as(elf.R_RISCV, @fromBackingInt(@intCast(pair.info.type)))) {
                    .PCREL_HI20 => try distance(is_small, S_ + A_ - P_),
                    .GOT_HI20 => try distance(is_small, G_ + GOT + A_ - P_),
                    .TLS_GOT_HI20 => try distance(is_small, target_.gotTpAddress(elf_file) + A_ - P_),
                    .TLS_GD_HI20 => try distance(is_small, target_.tlsGdAddress(elf_file) + A_ - P_),
                    else => unreachable,
                };
                relocs_log.debug("      [{x} => {x}]", .{ P_, disp + P_ });
                switch (r_type) {
                    .PCREL_LO12_I => riscv_util.writeInstI(code[r_offset..][0..4], @bitCast(disp)),
                    .PCREL_LO12_S => riscv_util.writeInstS(code[r_offset..][0..4], @bitCast(disp)),
                    else => unreachable,
                }
            },

            .LO12_I,
            .LO12_S,
            => {
                const disp: u32 = @bitCast(try distance(is_small, S + A));
                switch (r_type) {
                    .LO12_I => riscv_util.writeInstI(code[r_offset..][0..4], disp),
                    .LO12_S => riscv_util.writeInstS(code[r_offset..][0..4], disp),
                    else => unreachable,
                }
            },

            .TPREL_HI20 => {
                const val = try fit(i32, S + A - TP);
                riscv_util.writeInstU(code[r_offset..][0..4], @bitCast(val));
            },

            .TPREL_LO12_I,
            .TPREL_LO12_S,
            => {
                const val = try fit(i32, S + A - TP);
                switch (r_type) {
                    .TPREL_LO12_I => riscv_util.writeInstI(code[r_offset..][0..4], @bitCast(val)),
                    .TPREL_LO12_S => riscv_util.writeInstS(code[r_offset..][0..4], @bitCast(val)),
                    else => unreachable,
                }
            },

            .TPREL_ADD => {
                // TODO: annotates an ADD instruction that can be removed when TPREL is relaxed
            },

            .SET_ULEB128 => riscv_util.writeSetUleb(code[r_offset..], S + A),
            .SUB_ULEB128 => riscv_util.writeSubUleb(code[r_offset..], S + A),

            .TLSDESC_HI20,
            .TLSDESC_LOAD_LO12,
            .TLSDESC_ADD_LO12,
            .TLSDESC_CALL,
            => {
                const atom_addr = atom.address(elf_file);
                const first = if (r_type == .TLSDESC_HI20) rel else findHi20(it.relocs, S - atom_addr) orelse {
                    try atom.reportRelaxError(rel, target, elf_file);
                    return error.RelocFailure;
                };
                const ref_ = atom.file(elf_file).?.resolveSymbol(first.info.sym, elf_file);
                const variable = elf_file.symbol(ref_).?;
                const inst = code[r_offset..][0..4];
                if (variable.flags.has_tlsdesc) {
                    const from = atom_addr + @as(i64, @intCast(first.offset));
                    try more.applyDescriptor(r_type, variable.tlsDescAddress(elf_file) + first.addend - from, inst);
                } else {
                    try more.relaxDescriptor(r_type, variable.address(.{}, elf_file) + first.addend - TP, inst);
                }
            },

            else => if (more.scan(r_type) == .unknown)
                try atom.reportUnhandledRelocError(rel, elf_file)
            else
                more.apply(r_type, .{
                    .absolute = S + A,
                    .relative = if (is_small) try distance(true, S + A - P) else S + A - P,
                    .got_relative = got: {
                        const x = A - P + switch (r_type) {
                            .TLS_GOT_HI20 => target.gotTpAddress(elf_file),
                            .TLS_GD_HI20 => target.tlsGdAddress(elf_file),
                            else => G + GOT,
                        };
                        break :got if (is_small) try distance(true, x) else x;
                    },
                }, code[r_offset..]) catch |err| switch (err) {
                    error.Overflow => |e| return e,
                    error.UnexpectedRemainder => {
                        try atom.reportMisaligned(rel, target, elf_file);
                        return error.RelocFailure;
                    },
                },
        }
    }

    fn resolveRelocNonAlloc(
        atom: Atom,
        elf_file: *Elf,
        rel: elf.Elf64.Rela,
        target: *const Symbol,
        args: ResolveArgs,
        code: []u8,
    ) !void {
        dev.checkAny(&.{ .llvm_backend, .riscv64_backend });
        const r_type: elf.R_RISCV = @fromBackingInt(@intCast(rel.info.type));

        _, const A, const S, _, _, _, const DTP = args;

        switch (r_type) {
            .NONE => unreachable,

            .@"32" => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                mem.writeInt(u32, code[0..4], @truncate(value), .little)
            else
                mem.writeInt(u32, code[0..4], try fitEither(u32, S + A), .little),
            // The dynamic thread vector of RISC-V points 0x800 bytes into the block.
            .TLS_DTPREL64 => mem.writeInt(i64, code[0..8], S + A - DTP - 0x800, .little),
            .TLS_DTPREL32 => mem.writeInt(i32, code[0..4], try fit(i32, S + A - DTP - 0x800), .little),
            .@"64" => if (atom.debugTombstoneValue(target.*, elf_file)) |value|
                mem.writeInt(u64, code[0..8], value, .little)
            else
                mem.writeInt(i64, code[0..8], S + A, .little),
            .ADD8 => riscv_util.writeAddend(i8, .add, code[0..1], S + A),
            .SUB8 => riscv_util.writeAddend(i8, .sub, code[0..1], S + A),
            .ADD16 => riscv_util.writeAddend(i16, .add, code[0..2], S + A),
            .SUB16 => riscv_util.writeAddend(i16, .sub, code[0..2], S + A),
            .ADD32 => riscv_util.writeAddend(i32, .add, code[0..4], S + A),
            .SUB32 => riscv_util.writeAddend(i32, .sub, code[0..4], S + A),
            .ADD64 => riscv_util.writeAddend(i64, .add, code[0..8], S + A),
            .SUB64 => riscv_util.writeAddend(i64, .sub, code[0..8], S + A),

            .SET8 => mem.writeInt(i8, code[0..1], @as(i8, @truncate(S + A)), .little),
            .SET16 => mem.writeInt(i16, code[0..2], @as(i16, @truncate(S + A)), .little),
            .SET32 => mem.writeInt(i32, code[0..4], @as(i32, @truncate(S + A)), .little),

            .SET6 => riscv_util.writeSetSub6(.set, code[0..1], S + A),
            .SUB6 => riscv_util.writeSetSub6(.sub, code[0..1], S + A),

            .SET_ULEB128 => riscv_util.writeSetUleb(code, S + A),
            .SUB_ULEB128 => riscv_util.writeSubUleb(code, S + A),

            else => try atom.reportUnhandledRelocError(rel, elf_file),
        }
    }

    /// What an instruction with the upper 20 bits and one with the lower 12 make: of 32 bits, and
    /// a processor of 32 bits forgets what is above.
    fn distance(is_small: bool, value: i64) error{Overflow}!i32 {
        if (is_small) return @truncate(value);
        _ = math.cast(i32, value + 0x800) orelse return error.Overflow;
        return math.cast(i32, value) orelse error.Overflow;
    }

    /// Relocations are sorted by offset.
    fn findHi20(list: []const elf.Elf64.Rela, at: i64) ?elf.Elf64.Rela {
        const wanted = math.cast(u64, at) orelse return null;
        var low: usize = 0;
        var high = list.len;
        while (low < high) {
            const middle = (low + high) / 2;
            if (list[middle].offset < wanted) low = middle + 1 else high = middle;
        }
        for (list[low..]) |rel| {
            if (rel.offset != wanted) return null;
            if (more.isHi20(@fromBackingInt(@intCast(rel.info.type)))) return rel;
        }
        return null;
    }

    const riscv_util = @import("../riscv.sig");
    const more = @import("riscv64.sig");
};

const ResolveArgs = struct { i64, i64, i64, i64, i64, i64, i64 };

const RelocError = error{
    Overflow,
    OutOfMemory,
    NoSpaceLeft,
    RelocFailure,
    RelaxFailure,
    UnsupportedCpuArch,
};

const RelocsIterator = struct {
    relocs: []const elf.Elf64.Rela,
    pos: i64 = -1,

    fn next(it: *RelocsIterator) ?elf.Elf64.Rela {
        it.pos += 1;
        if (it.pos >= it.relocs.len) return null;
        return it.relocs[@intCast(it.pos)];
    }

    fn prev(it: *RelocsIterator) ?elf.Elf64.Rela {
        if (it.pos == -1) return null;
        const rel = it.relocs[@intCast(it.pos)];
        it.pos -= 1;
        return rel;
    }

    fn skip(it: *RelocsIterator, num: usize) void {
        assert(num > 0);
        it.pos += @intCast(num);
    }
};

pub const Extra = struct {
    /// Index of the range extension thunk of this atom.
    thunk: u32 = 0,

    /// Start index of FDEs referencing this atom.
    fde_start: u32 = 0,

    /// Count of FDEs referencing this atom.
    fde_count: u32 = 0,

    /// Start index of relocations belonging to this atom.
    rel_index: u32 = 0,

    /// Count of relocations belonging to this atom.
    rel_count: u32 = 0,

    pub const AsOptionals = struct {
        thunk: ?u32 = null,
        fde_start: ?u32 = null,
        fde_count: ?u32 = null,
        rel_index: ?u32 = null,
        rel_count: ?u32 = null,
    };
};

const std = @import("std");
const assert = std.safety.assert;
const elf = std.elf;
const log = std.log.scoped(.link);
const math = std.math;
const mem = std.mem;
const relocs_log = std.log.scoped(.link_relocs);
const Allocator = mem.Allocator;
const Writer = std.Io.Writer;

const eh_frame = @import("eh_frame.sig");
const relocation = @import("relocation.sig");

const Atom = @This();
const Elf = @import("../Elf.sig");
const Fde = eh_frame.Fde;
const File = @import("file.sig").File;
const Object = @import("Object.sig");
const Symbol = @import("Symbol.sig");
const Thunk = @import("Thunk.sig");
const ZigObject = @import("ZigObject.sig");
const dev = @import("../../dev.sig");
