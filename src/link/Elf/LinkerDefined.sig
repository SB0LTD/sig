index: File.Index,

symtab: std.ArrayList(elf.Elf64.Sym) = .empty,
strtab: std.ArrayList(u8) = .empty,

symbols: std.ArrayList(Symbol) = .empty,
symbols_extra: std.ArrayList(u32) = .empty,
symbols_resolver: std.ArrayList(Elf.SymbolResolver.Index) = .empty,

entry_index: ?Symbol.Index = null,
dynamic_index: ?Symbol.Index = null,
ehdr_start_index: ?Symbol.Index = null,
init_array_start_index: ?Symbol.Index = null,
init_array_end_index: ?Symbol.Index = null,
fini_array_start_index: ?Symbol.Index = null,
fini_array_end_index: ?Symbol.Index = null,
preinit_array_start_index: ?Symbol.Index = null,
preinit_array_end_index: ?Symbol.Index = null,
got_index: ?Symbol.Index = null,
plt_index: ?Symbol.Index = null,
end_index: ?Symbol.Index = null,
gnu_eh_frame_hdr_index: ?Symbol.Index = null,
dso_handle_index: ?Symbol.Index = null,
rela_iplt_start_index: ?Symbol.Index = null,
rela_iplt_end_index: ?Symbol.Index = null,
global_pointer_index: ?Symbol.Index = null,
start_stop_indexes: std.ArrayList(u32) = .empty,
/// Symbols that traditional linkers define only when an input file refers to them. Index `i` is the
/// symbol named `optional_names[i]`.
optional_indexes: [optional_names.len]Symbol.Index = undefined,
/// Symbols that must be found (`-u`): they pull archive members in and are never collected.
forced_indexes: std.ArrayList(Symbol.Index) = .empty,
/// Index of the first symbol of the linker script, which are in the order of `ScriptLayout.symbols`.
script_symbols_start: Symbol.Index = 0,

output_symtab_ctx: Elf.SymtabCtx = .{},

const optional_names = [_][]const u8{
    "__bss_start", "edata", "_edata", "etext", "_etext", "end", "__executable_start",
    "__exidx_start", "__exidx_end",
};

pub fn deinit(self: *LinkerDefined, allocator: Allocator) void {
    self.symtab.deinit(allocator);
    self.strtab.deinit(allocator);
    self.symbols.deinit(allocator);
    self.symbols_extra.deinit(allocator);
    self.symbols_resolver.deinit(allocator);
    self.start_stop_indexes.deinit(allocator);
    self.forced_indexes.deinit(allocator);
}

pub fn init(self: *LinkerDefined, allocator: Allocator) !void {
    // Null byte in strtab
    try self.strtab.append(allocator, 0);
}

fn newSymbolAssumeCapacity(self: *LinkerDefined, name_off: u32, elf_file: *Elf) Symbol.Index {
    const esym_index: u32 = @intCast(self.symtab.items.len);
    const esym = self.symtab.addOneAssumeCapacity();
    esym.* = .{
        .name = name_off,
        .info = .{ .bind = .WEAK, .type = .NOTYPE },
        .other = .{ .visibility = .HIDDEN },
        .shndx = elf.SHN_ABS,
        .value = 0,
        .size = 0,
    };
    const index = self.addSymbolAssumeCapacity();
    const symbol = &self.symbols.items[index];
    symbol.name_offset = name_off;
    symbol.extra_index = self.addSymbolExtraAssumeCapacity(.{});
    symbol.ref = .{ .index = 0, .file = 0 };
    symbol.esym_index = esym_index;
    symbol.version_index = elf_file.default_sym_version;
    return index;
}

/// A symbol that the linker only refers to: input files define it.
fn newUndefinedAssumeCapacity(self: *LinkerDefined, name_off: u32, elf_file: *Elf) Symbol.Index {
    const index = self.newSymbolAssumeCapacity(name_off, elf_file);
    self.symtab.items[self.symbols.items[index].esym_index].shndx = elf.SHN_UNDEF;
    return index;
}

/// Keeps the files that define the entry point and the `-u` symbols.
pub fn markLive(self: *LinkerDefined, elf_file: *Elf) void {
    if (self.entry_index) |index| self.markSymbolLive(index, elf_file);
    for (self.forced_indexes.items) |index| self.markSymbolLive(index, elf_file);
}

fn markSymbolLive(self: *LinkerDefined, index: Symbol.Index, elf_file: *Elf) void {
    const sym = elf_file.symbol(self.resolveSymbol(index, elf_file)) orelse return;
    const file = sym.file(elf_file).?;
    if (file.isAlive()) return;
    file.setAlive();
    file.markLive(elf_file);
}

pub fn initSymbols(self: *LinkerDefined, elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;

    var nsyms: usize = 0;
    if (elf_file.entry_name) |_| {
        nsyms += 1; // entry
    }
    nsyms += optional_names.len;
    nsyms += elf_file.opts.undefined_symbols.len;
    nsyms += 1; // _DYNAMIC
    nsyms += 1; // __ehdr_start
    nsyms += 1; // __init_array_start
    nsyms += 1; // __init_array_end
    nsyms += 1; // __fini_array_start
    nsyms += 1; // __fini_array_end
    nsyms += 1; // __preinit_array_start
    nsyms += 1; // __preinit_array_end
    nsyms += 1; // _GLOBAL_OFFSET_TABLE_
    nsyms += 1; // _PROCEDURE_LINKAGE_TABLE_
    nsyms += 1; // _end
    if (elf_file.base.comp.link_eh_frame_hdr) {
        nsyms += 1; // __GNU_EH_FRAME_HDR
    }
    nsyms += 1; // __dso_handle
    nsyms += 1; // __rela_iplt_start
    nsyms += 1; // __rela_iplt_end
    if (elf_file.getTarget().cpu.arch.isRiscv() and !elf_file.isEffectivelyDynLib()) {
        nsyms += 1; // __global_pointer$
    }

    try self.symtab.ensureTotalCapacityPrecise(gpa, nsyms);
    try self.symbols.ensureTotalCapacityPrecise(gpa, nsyms);
    try self.symbols_extra.ensureTotalCapacityPrecise(gpa, nsyms * @sizeOf(Symbol.Extra));
    try self.symbols_resolver.ensureTotalCapacityPrecise(gpa, nsyms);
    self.symbols_resolver.resize(gpa, nsyms) catch unreachable;
    @memset(self.symbols_resolver.items, 0);

    if (elf_file.entry_name) |name| {
        self.entry_index = self.newUndefinedAssumeCapacity(try self.addString(gpa, name), elf_file);
    }
    for (&self.optional_indexes, optional_names) |*index, name| {
        index.* = self.newUndefinedAssumeCapacity(try self.addString(gpa, name), elf_file);
    }
    try self.forced_indexes.ensureTotalCapacityPrecise(gpa, elf_file.opts.undefined_symbols.len);
    for (elf_file.opts.undefined_symbols) |name| {
        self.forced_indexes.appendAssumeCapacity(
            self.newUndefinedAssumeCapacity(try self.addString(gpa, name), elf_file),
        );
    }

    self.dynamic_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "_DYNAMIC"), elf_file);
    self.ehdr_start_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__ehdr_start"), elf_file);
    self.init_array_start_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__init_array_start"), elf_file);
    self.init_array_end_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__init_array_end"), elf_file);
    self.fini_array_start_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__fini_array_start"), elf_file);
    self.fini_array_end_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__fini_array_end"), elf_file);
    self.preinit_array_start_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__preinit_array_start"), elf_file);
    self.preinit_array_end_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__preinit_array_end"), elf_file);
    self.got_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "_GLOBAL_OFFSET_TABLE_"), elf_file);
    self.plt_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "_PROCEDURE_LINKAGE_TABLE_"), elf_file);
    self.end_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "_end"), elf_file);

    if (elf_file.base.comp.link_eh_frame_hdr) {
        self.gnu_eh_frame_hdr_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__GNU_EH_FRAME_HDR"), elf_file);
    }

    self.dso_handle_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__dso_handle"), elf_file);
    self.rela_iplt_start_index = self.newSymbolAssumeCapacity(try self.addString(gpa, if (elf_file.implicitAddends()) "__rel_iplt_start" else "__rela_iplt_start"), elf_file);
    self.rela_iplt_end_index = self.newSymbolAssumeCapacity(try self.addString(gpa, if (elf_file.implicitAddends()) "__rel_iplt_end" else "__rela_iplt_end"), elf_file);

    if (elf_file.getTarget().cpu.arch.isRiscv() and !elf_file.isEffectivelyDynLib()) {
        self.global_pointer_index = self.newSymbolAssumeCapacity(try self.addString(gpa, "__global_pointer$"), elf_file);
    }
}

/// Adds the symbols that the linker script defines, and the ones that it refers to.
pub fn addScriptSymbols(self: *LinkerDefined, layout: *ScriptLayout, elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;
    const nsyms = layout.symbols.count() + layout.references.count();
    try self.symtab.ensureUnusedCapacity(gpa, nsyms);
    try self.symbols.ensureUnusedCapacity(gpa, nsyms);
    try self.symbols_extra.ensureUnusedCapacity(gpa, nsyms * @sizeOf(Symbol.Extra));
    try self.symbols_resolver.ensureUnusedCapacity(gpa, nsyms);
    try self.forced_indexes.ensureUnusedCapacity(gpa, layout.references.count());

    self.script_symbols_start = @intCast(self.symbols.items.len);
    for (layout.symbols.keys(), layout.symbols.values()) |name, *entry| {
        entry.index = self.newUndefinedAssumeCapacity(try self.addString(gpa, name), elf_file);
        self.symbols_resolver.appendAssumeCapacity(0);
        self.symbols.items[entry.index].flags.is_absolute = entry.absolute;
    }
    for (layout.references.keys(), layout.references.values()) |name, *entry| {
        entry.index = self.newUndefinedAssumeCapacity(try self.addString(gpa, name), elf_file);
        self.symbols_resolver.appendAssumeCapacity(0);
        if (!entry.weak) self.forced_indexes.appendAssumeCapacity(entry.index);
    }
}

pub fn initStartStopSymbols(self: *LinkerDefined, elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;
    const slice = elf_file.sections.slice();

    var nsyms: usize = 0;
    for (slice.items(.shdr)) |shdr| {
        if (elf_file.getStartStopBasename(shdr)) |_| {
            nsyms += 2; // __start_, __stop_
        }
    }

    try self.start_stop_indexes.ensureTotalCapacityPrecise(gpa, nsyms);
    try self.symtab.ensureUnusedCapacity(gpa, nsyms);
    try self.symbols.ensureUnusedCapacity(gpa, nsyms);
    try self.symbols_extra.ensureUnusedCapacity(gpa, nsyms * @sizeOf(Symbol.Extra));
    try self.symbols_resolver.ensureUnusedCapacity(gpa, nsyms);

    for (slice.items(.shdr)) |shdr| {
        // TODO use getOrPut for incremental so that we don't create duplicates
        if (elf_file.getStartStopBasename(shdr)) |name| {
            const start_name = try gpa.printSentinel("__start_{s}", .{name}, 0);
            defer gpa.free(start_name);
            const stop_name = try gpa.printSentinel("__stop_{s}", .{name}, 0);
            defer gpa.free(stop_name);

            for (&[_][]const u8{ start_name, stop_name }) |nn| {
                const index = self.newSymbolAssumeCapacity(try self.addString(gpa, nn), elf_file);
                self.start_stop_indexes.appendAssumeCapacity(index);
                const gop = try elf_file.resolver.getOrPut(gpa, .{
                    .index = index,
                    .file = self.index,
                }, elf_file);
                // A definition in an input file wins.
                if (!gop.found_existing or elf_file.symbol(gop.ref.*) == null) {
                    gop.ref.* = .{ .index = index, .file = self.index };
                }
                self.symbols_resolver.appendAssumeCapacity(gop.index);
            }
        }
    }
}

pub fn resolveSymbols(self: *LinkerDefined, elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;

    for (self.symtab.items, self.symbols_resolver.items, 0..) |esym, *resolv, i| {
        const gop = try elf_file.resolver.getOrPut(gpa, .{
            .index = @intCast(i),
            .file = self.index,
        }, elf_file);
        if (!gop.found_existing) {
            gop.ref.* = .{ .index = 0, .file = 0 };
        }
        resolv.* = gop.index;

        if (elf_file.script) |layout| {
            if (i >= self.script_symbols_start and i - self.script_symbols_start < layout.symbols.count()) {
                // An assignment replaces other definitions, `PROVIDE` only defines what is missing. The
                // usual symbols of the linker come first in this file and give way to both.
                if (layout.symbols.values()[i - self.script_symbols_start].provide) {
                    if (!gop.found_existing) continue;
                    if (elf_file.symbol(gop.ref.*) != null and gop.ref.file != self.index) continue;
                }
                self.symtab.items[i].shndx = elf.SHN_ABS;
                gop.ref.* = .{ .index = @intCast(i), .file = self.index };
                continue;
            }
        }

        if (esym.shndx == elf.SHN_UNDEF) {
            // Input files were resolved before: an entry that exists without a definition is a
            // reference that nothing satisfied.
            if (gop.found_existing and elf_file.symbol(gop.ref.*) == null and
                mem.findScalar(Symbol.Index, &self.optional_indexes, @intCast(i)) != null)
            {
                self.symtab.items[i].shndx = elf.SHN_ABS;
                gop.ref.* = .{ .index = @intCast(i), .file = self.index };
            }
            continue;
        }
        if (elf_file.symbol(gop.ref.*) == null) {
            gop.ref.* = .{ .index = @intCast(i), .file = self.index };
            continue;
        }

        if (self.asFile().symbolRank(esym, false) < elf_file.symbol(gop.ref.*).?.symbolRank(elf_file)) {
            gop.ref.* = .{ .index = @intCast(i), .file = self.index };
        }
    }
}

pub fn allocateSymbols(self: *LinkerDefined, elf_file: *Elf) void {
    const comp = elf_file.base.comp;
    const link_mode = comp.config.link_mode;
    const shdrs = elf_file.sections.items(.shdr);

    const allocSymbol = struct {
        fn allocSymbol(ld: *LinkerDefined, index: Symbol.Index, value: u64, osec: u32, ef: *Elf) void {
            const ref = ld.resolveSymbol(index, ef);
            // A definition in an input file keeps its value.
            if (ref.file != ld.index) return;
            const sym = ef.symbol(ref).?;
            sym.value = @intCast(value);
            sym.output_section_index = osec;
        }
    }.allocSymbol;

    // _DYNAMIC
    if (elf_file.section_indexes.dynamic) |shndx| {
        const shdr = shdrs[shndx];
        allocSymbol(self, self.dynamic_index.?, shdr.addr, shndx, elf_file);
    }

    // __ehdr_start
    allocSymbol(self, self.ehdr_start_index.?, elf_file.image_base, 1, elf_file);

    // __init_array_start, __init_array_end
    if (elf_file.sectionByName(".init_array")) |shndx| {
        const shdr = shdrs[shndx];
        allocSymbol(self, self.init_array_start_index.?, shdr.addr, shndx, elf_file);
        allocSymbol(self, self.init_array_end_index.?, shdr.addr + shdr.size, shndx, elf_file);
    }

    // __fini_array_start, __fini_array_end
    if (elf_file.sectionByName(".fini_array")) |shndx| {
        const shdr = shdrs[shndx];
        allocSymbol(self, self.fini_array_start_index.?, shdr.addr, shndx, elf_file);
        allocSymbol(self, self.fini_array_end_index.?, shdr.addr + shdr.size, shndx, elf_file);
    }

    // __preinit_array_start, __preinit_array_end
    if (elf_file.sectionByName(".preinit_array")) |shndx| {
        const shdr = shdrs[shndx];
        allocSymbol(self, self.preinit_array_start_index.?, shdr.addr, shndx, elf_file);
        allocSymbol(self, self.preinit_array_end_index.?, shdr.addr + shdr.size, shndx, elf_file);
    }

    // _GLOBAL_OFFSET_TABLE_
    if (elf_file.getTarget().cpu.arch == .x86_64 or elf_file.getTarget().cpu.arch == .x86) {
        if (elf_file.section_indexes.got_plt) |shndx| {
            const shdr = shdrs[shndx];
            allocSymbol(self, self.got_index.?, shdr.addr, shndx, elf_file);
        }
    } else {
        if (elf_file.section_indexes.got) |shndx| {
            const shdr = shdrs[shndx];
            allocSymbol(self, self.got_index.?, shdr.addr, shndx, elf_file);
        }
    }

    // _PROCEDURE_LINKAGE_TABLE_
    if (elf_file.section_indexes.plt) |shndx| {
        const shdr = shdrs[shndx];
        allocSymbol(self, self.plt_index.?, shdr.addr, shndx, elf_file);
    }

    // __dso_handle
    if (self.dso_handle_index) |index| {
        if (self.resolveSymbol(index, elf_file).file == self.index) {
            const shdr = shdrs[1];
            allocSymbol(self, index, shdr.addr, 0, elf_file);
        }
    }

    // __GNU_EH_FRAME_HDR
    if (elf_file.section_indexes.eh_frame_hdr) |shndx| {
        const shdr = shdrs[shndx];
        allocSymbol(self, self.gnu_eh_frame_hdr_index.?, shdr.addr, shndx, elf_file);
    }

    // __rela_iplt_start, __rela_iplt_end
    if (elf_file.section_indexes.rela_dyn) |shndx| blk: {
        if (link_mode != .static or comp.config.pie) break :blk;
        const shdr = shdrs[shndx];
        const end_addr = shdr.addr + shdr.size;
        const start_addr = end_addr - elf_file.calcNumIRelativeRelocs() * elf_file.relocSize();
        allocSymbol(self, self.rela_iplt_start_index.?, start_addr, shndx, elf_file);
        allocSymbol(self, self.rela_iplt_end_index.?, end_addr, shndx, elf_file);
    }

    // _end, end, __bss_start, edata, _edata, etext, _etext, __executable_start
    {
        const Boundary = struct { value: u64 = 0, osec: u32 = 0 };
        var end: Boundary = .{};
        var data_end: Boundary = .{};
        var text_end: Boundary = .{};
        var bss_start: ?Boundary = null;
        for (shdrs, 0..) |shdr, i| {
            const shf = shdr.flags.shf;
            if (!shf.ALLOC) continue;
            const zerofill = shdr.type == .NOBITS;
            if (zerofill and shf.TLS) continue;
            const shndx: u32 = @intCast(i);
            const shdr_end: Boundary = .{ .value = shdr.addr + shdr.size, .osec = shndx };
            if (shdr_end.value >= end.value) end = shdr_end;
            if (shf.EXECINSTR and shdr_end.value >= text_end.value) text_end = shdr_end;
            if (!zerofill and shf.WRITE and shdr_end.value >= data_end.value) data_end = shdr_end;
            if (zerofill and (bss_start == null or shdr.addr < bss_start.?.value))
                bss_start = .{ .value = shdr.addr, .osec = shndx };
        }
        if (data_end.osec == 0) data_end = if (text_end.osec != 0) text_end else end;
        allocSymbol(self, self.end_index.?, end.value, end.osec, elf_file);
        for (self.optional_indexes, optional_names) |index, name| {
            const boundary: Boundary = if (mem.eql(u8, name, "__bss_start"))
                bss_start orelse data_end
            else if (mem.eql(u8, name, "edata") or mem.eql(u8, name, "_edata"))
                data_end
            else if (mem.eql(u8, name, "etext") or mem.eql(u8, name, "_etext"))
                text_end
            else if (mem.eql(u8, name, "__executable_start"))
                .{ .value = elf_file.image_base, .osec = 1 }
            else if (mem.startsWith(u8, name, "__exidx_")) exidx: {
                const shndx = elf_file.sectionByName(".ARM.exidx") orelse break :exidx .{};
                const at_end = mem.eql(u8, name, "__exidx_end");
                break :exidx .{ .value = shdrs[shndx].addr + (if (at_end) shdrs[shndx].size else 0), .osec = shndx };
            } else
                end;
            allocSymbol(self, index, boundary.value, boundary.osec, elf_file);
        }
    }

    // __global_pointer$
    if (self.global_pointer_index) |index| {
        const opt_shndx = elf_file.sectionByName(".sdata") orelse elf_file.sectionByName(".data");
        const value: u64, const osec: u32 = if (opt_shndx) |shndx| .{ shdrs[shndx].addr + 0x800, shndx } else .{ 0, 0 };
        allocSymbol(self, index, value, osec, elf_file);
    }

    // __start_*, __stop_*
    {
        var index: usize = 0;
        while (index < self.start_stop_indexes.items.len) : (index += 2) {
            const start_ref = self.resolveSymbol(self.start_stop_indexes.items[index], elf_file);
            const start = elf_file.symbol(start_ref).?;
            const name = start.name(elf_file);
            const stop_ref = self.resolveSymbol(self.start_stop_indexes.items[index + 1], elf_file);
            const stop = elf_file.symbol(stop_ref).?;
            const shndx = elf_file.sectionByName(name["__start_".len..]).?;
            const shdr = shdrs[shndx];
            if (start_ref.file == self.index) {
                start.value = @intCast(shdr.addr);
                start.output_section_index = shndx;
            }
            if (stop_ref.file == self.index) {
                stop.value = @intCast(shdr.addr + shdr.size);
                stop.output_section_index = shndx;
            }
        }
    }
}

pub fn updateSymtabSize(self: *LinkerDefined, elf_file: *Elf) void {
    for (self.symbols.items, self.symbols_resolver.items) |*global, resolv| {
        const ref = elf_file.resolver.get(resolv).?;
        const ref_sym = elf_file.symbol(ref) orelse continue;
        if (ref_sym.file(elf_file).?.index() != self.index) continue;
        global.flags.output_symtab = true;
        if (global.isLocal(elf_file)) {
            global.addExtra(.{ .symtab = self.output_symtab_ctx.nlocals }, elf_file);
            self.output_symtab_ctx.nlocals += 1;
        } else {
            global.addExtra(.{ .symtab = self.output_symtab_ctx.nglobals }, elf_file);
            self.output_symtab_ctx.nglobals += 1;
        }
        self.output_symtab_ctx.strsize += @as(u32, @intCast(global.name(elf_file).len)) + 1;
    }
}

pub fn writeSymtab(self: *LinkerDefined, elf_file: *Elf) void {
    for (self.symbols.items, self.symbols_resolver.items) |global, resolv| {
        const ref = elf_file.resolver.get(resolv).?;
        const ref_sym = elf_file.symbol(ref) orelse continue;
        if (ref_sym.file(elf_file).?.index() != self.index) continue;
        const idx = global.outputSymtabIndex(elf_file) orelse continue;
        const st_name = @as(u32, @intCast(elf_file.strtab.items.len));
        elf_file.strtab.appendSliceAssumeCapacity(global.name(elf_file));
        elf_file.strtab.appendAssumeCapacity(0);
        const out_sym = &elf_file.symtab.items[idx];
        out_sym.name = st_name;
        global.setOutputSym(elf_file, out_sym);
    }
}

pub fn dynamicSymbol(self: LinkerDefined, elf_file: *Elf) ?*Symbol {
    const index = self.dynamic_index orelse return null;
    const resolv = self.resolveSymbol(index, elf_file);
    return elf_file.symbol(resolv);
}

pub fn entrySymbol(self: LinkerDefined, elf_file: *Elf) ?*Symbol {
    const index = self.entry_index orelse return null;
    const resolv = self.resolveSymbol(index, elf_file);
    return elf_file.symbol(resolv);
}

pub fn asFile(self: *LinkerDefined) File {
    return .{ .linker_defined = self };
}

fn addString(self: *LinkerDefined, allocator: Allocator, str: []const u8) !u32 {
    const off: u32 = @intCast(self.strtab.items.len);
    try self.strtab.ensureUnusedCapacity(allocator, str.len + 1);
    self.strtab.appendSliceAssumeCapacity(str);
    self.strtab.appendAssumeCapacity(0);
    return off;
}

pub fn getString(self: LinkerDefined, off: u32) [:0]const u8 {
    assert(off < self.strtab.items.len);
    return mem.sliceTo(@as([*:0]const u8, @ptrCast(self.strtab.items.ptr + off)), 0);
}

pub fn resolveSymbol(self: LinkerDefined, index: Symbol.Index, elf_file: *Elf) Elf.Ref {
    const resolv = self.symbols_resolver.items[index];
    return elf_file.resolver.get(resolv).?;
}

fn addSymbol(self: *LinkerDefined, allocator: Allocator) !Symbol.Index {
    try self.symbols.ensureUnusedCapacity(allocator, 1);
    return self.addSymbolAssumeCapacity();
}

fn addSymbolAssumeCapacity(self: *LinkerDefined) Symbol.Index {
    const index: Symbol.Index = @intCast(self.symbols.items.len);
    self.symbols.appendAssumeCapacity(.{ .file_index = self.index });
    return index;
}

pub fn addSymbolExtra(self: *LinkerDefined, allocator: Allocator, extra: Symbol.Extra) !u32 {
    const field_count = @typeInfo(Symbol.Extra).@"struct".field_names.len;
    try self.symbols_extra.ensureUnusedCapacity(allocator, field_count);
    return self.addSymbolExtraAssumeCapacity(extra);
}

pub fn addSymbolExtraAssumeCapacity(self: *LinkerDefined, extra: Symbol.Extra) u32 {
    const index = @as(u32, @intCast(self.symbols_extra.items.len));
    const info = @typeInfo(Symbol.Extra).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        self.symbols_extra.appendAssumeCapacity(switch (field_type) {
            u32 => @field(extra, field_name),
            else => @compileError("bad field type"),
        });
    }
    return index;
}

pub fn symbolExtra(self: *LinkerDefined, index: u32) Symbol.Extra {
    const info = @typeInfo(Symbol.Extra).@"struct";
    var i: usize = index;
    var result: Symbol.Extra = undefined;
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        @field(result, field_name) = switch (field_type) {
            u32 => self.symbols_extra.items[i],
            else => @compileError("bad field type"),
        };
        i += 1;
    }
    return result;
}

pub fn setSymbolExtra(self: *LinkerDefined, index: u32, extra: Symbol.Extra) void {
    const info = @typeInfo(Symbol.Extra).@"struct";
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        self.symbols_extra.items[index + i] = switch (field_type) {
            u32 => @field(extra, field_name),
            else => @compileError("bad field type"),
        };
    }
}

pub fn fmtSymtab(self: *LinkerDefined, elf_file: *Elf) std.fmt.Alt(Format, Format.symtab) {
    return .{ .data = .{
        .self = self,
        .elf_file = elf_file,
    } };
}

const Format = struct {
    self: *LinkerDefined,
    elf_file: *Elf,

    fn symtab(ctx: Format, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self = ctx.self;
        const elf_file = ctx.elf_file;
        try writer.writeAll("  globals\n");
        for (self.symbols.items, 0..) |sym, i| {
            const ref = self.resolveSymbol(@intCast(i), elf_file);
            if (elf_file.symbol(ref)) |ref_sym| {
                try writer.print("    {f}\n", .{ref_sym.fmt(elf_file)});
            } else {
                try writer.print("    {s} : unclaimed\n", .{sym.name(elf_file)});
            }
        }
    }
};

const assert = std.safety.assert;
const elf = std.elf;
const mem = std.mem;
const std = @import("std");

const Allocator = mem.Allocator;
const Atom = @import("Atom.sig");
const Elf = @import("../Elf.sig");
const File = @import("file.sig").File;
const LinkerDefined = @This();
const ScriptLayout = @import("ScriptLayout.sig");
const Symbol = @import("Symbol.sig");
