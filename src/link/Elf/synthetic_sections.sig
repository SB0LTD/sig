pub const DynamicSection = struct {
    soname: ?u32 = null,
    needed: std.ArrayList(u32) = .empty,
    rpath: u32 = 0,

    pub fn deinit(dt: *DynamicSection, allocator: Allocator) void {
        dt.needed.deinit(allocator);
    }

    pub fn addNeeded(dt: *DynamicSection, shared: *SharedObject, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const off = try elf_file.insertDynString(shared.soname());
        try dt.needed.append(gpa, off);
    }

    pub fn setRpath(dt: *DynamicSection, rpath_list: []const []const u8, elf_file: *Elf) !void {
        if (rpath_list.len == 0) return;
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        var rpath: std.ArrayList(u8) = .empty;
        defer rpath.deinit(gpa);
        for (rpath_list, 0..) |path, i| {
            if (i > 0) try rpath.append(gpa, ':');
            try rpath.appendSlice(gpa, path);
        }
        dt.rpath = try elf_file.insertDynString(rpath.items);
    }

    pub fn setSoname(dt: *DynamicSection, soname: []const u8, elf_file: *Elf) !void {
        dt.soname = try elf_file.insertDynString(soname);
    }

    fn getFlags(dt: DynamicSection, elf_file: *Elf) ?u64 {
        _ = dt;
        var flags: u64 = 0;
        if (elf_file.z_now) {
            flags |= elf.DF_BIND_NOW;
        }
        if (elf_file.z_origin) flags |= elf.DF_ORIGIN;
        if (elf_file.opts.bind_globals_locally and elf_file.isEffectivelyDynLib()) flags |= elf.DF_SYMBOLIC;
        for (elf_file.got.entries.items) |entry| switch (entry.tag) {
            .gottp => {
                flags |= elf.DF_STATIC_TLS;
                break;
            },
            else => {},
        };
        if (elf_file.has_text_reloc) {
            flags |= elf.DF_TEXTREL;
        }
        return if (flags > 0) flags else null;
    }

    fn getFlags1(dt: DynamicSection, elf_file: *Elf) ?u64 {
        const comp = elf_file.base.comp;
        _ = dt;
        var flags_1: u64 = 0;
        if (elf_file.z_now) {
            flags_1 |= elf.DF_1_NOW;
        }
        if (elf_file.base.isExe() and comp.config.pie) {
            flags_1 |= elf.DF_1_PIE;
        }
        if (elf_file.z_nodelete) flags_1 |= elf.DF_1_NODELETE;
        if (elf_file.z_origin) flags_1 |= elf.DF_1_ORIGIN;
        return if (flags_1 > 0) flags_1 else null;
    }

    pub fn size(dt: DynamicSection, elf_file: *Elf) usize {
        var nentries: usize = 0;
        nentries += dt.needed.items.len; // NEEDED
        if (dt.soname != null) nentries += 1; // SONAME
        if (dt.rpath > 0) nentries += 1; // RUNPATH
        if (elf_file.sectionByName(".init") != null) nentries += 1; // INIT
        if (elf_file.sectionByName(".fini") != null) nentries += 1; // FINI
        if (elf_file.sectionByName(".preinit_array") != null) nentries += 2; // PREINIT_ARRAY
        if (elf_file.sectionByName(".init_array") != null) nentries += 2; // INIT_ARRAY
        if (elf_file.sectionByName(".fini_array") != null) nentries += 2; // FINI_ARRAY
        if (elf_file.section_indexes.rela_dyn != null) nentries += 3; // RELA
        if (elf_file.section_indexes.rela_plt != null) nentries += 3; // JMPREL
        if (elf_file.section_indexes.got_plt != null) nentries += 1; // PLTGOT
        if (elf_file.section_indexes.hash != null) nentries += 1; // HASH
        if (elf_file.section_indexes.gnu_hash != null) nentries += 1; // GNU_HASH
        if (elf_file.has_text_reloc) nentries += 1; // TEXTREL
        nentries += 1; // SYMTAB
        nentries += 1; // SYMENT
        nentries += 1; // STRTAB
        nentries += 1; // STRSZ
        if (elf_file.section_indexes.versym != null) nentries += 1; // VERSYM
        if (elf_file.section_indexes.verneed != null) nentries += 2; // VERNEED
        if (elf_file.section_indexes.verdef != null) nentries += 2; // VERDEF
        if (dt.getFlags(elf_file) != null) nentries += 1; // FLAGS
        if (dt.getFlags1(elf_file) != null) nentries += 1; // FLAGS_1
        if (!elf_file.isEffectivelyDynLib()) nentries += 1; // DEBUG
        nentries += 1; // NULL
        return nentries * class32.size(elf.Elf64.Dyn, elf_file.ptr_width == .p32);
    }

    pub fn write(dt: DynamicSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const small = elf_file.ptr_width == .p32;
        const shdrs = elf_file.sections.items(.shdr);

        // NEEDED
        for (dt.needed.items) |off| {
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .NEEDED }, .val = off }, small);
        }

        if (dt.soname) |off| {
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .SONAME }, .val = off }, small);
        }

        // RUNPATH, or RPATH with `--disable-new-dtags`
        if (dt.rpath > 0) {
            const tag: elf.DT = if (elf_file.opts.new_dtags) .RUNPATH else .RPATH;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = tag }, .val = dt.rpath }, small);
        }

        // INIT
        if (elf_file.sectionByName(".init")) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .INIT }, .val = addr }, small);
        }

        // FINI
        if (elf_file.sectionByName(".fini")) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .FINI }, .val = addr }, small);
        }

        // PREINIT_ARRAY
        if (elf_file.sectionByName(".preinit_array")) |shndx| {
            const shdr = shdrs[shndx];
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .PREINIT_ARRAY }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .PREINIT_ARRAYSZ }, .val = shdr.size }, small);
        }

        // INIT_ARRAY
        if (elf_file.sectionByName(".init_array")) |shndx| {
            const shdr = shdrs[shndx];
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .INIT_ARRAY }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .INIT_ARRAYSZ }, .val = shdr.size }, small);
        }

        // FINI_ARRAY
        if (elf_file.sectionByName(".fini_array")) |shndx| {
            const shdr = shdrs[shndx];
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .FINI_ARRAY }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .FINI_ARRAYSZ }, .val = shdr.size }, small);
        }

        // RELA
        if (elf_file.section_indexes.rela_dyn) |shndx| {
            const shdr = shdrs[shndx];
            const tags: [3]elf.DT = if (shdr.type == .REL) .{ .REL, .RELSZ, .RELENT } else .{ .RELA, .RELASZ, .RELAENT };
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = tags[0] }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = tags[1] }, .val = shdr.size }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = tags[2] }, .val = shdr.entsize }, small);
        }

        // JMPREL
        if (elf_file.section_indexes.rela_plt) |shndx| {
            const shdr = shdrs[shndx];
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .JMPREL }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .PLTRELSZ }, .val = shdr.size }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .PLTREL }, .val = if (shdr.type == .REL) elf.DT_REL else elf.DT_RELA }, small);
        }

        // PLTGOT
        if (elf_file.section_indexes.got_plt) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .PLTGOT }, .val = addr }, small);
        }

        if (elf_file.section_indexes.hash) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .HASH }, .val = addr }, small);
        }

        if (elf_file.section_indexes.gnu_hash) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .GNU_HASH }, .val = addr }, small);
        }

        // TEXTREL
        if (elf_file.has_text_reloc) {
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .TEXTREL }, .val = 0 }, small);
        }

        // SYMTAB + SYMENT
        {
            assert(elf_file.section_indexes.dynsymtab != null);
            const shdr = shdrs[elf_file.section_indexes.dynsymtab.?];
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .SYMTAB }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .SYMENT }, .val = shdr.entsize }, small);
        }

        // STRTAB + STRSZ
        {
            assert(elf_file.section_indexes.dynstrtab != null);
            const shdr = shdrs[elf_file.section_indexes.dynstrtab.?];
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .STRTAB }, .val = shdr.addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .STRSZ }, .val = shdr.size }, small);
        }

        // VERSYM
        if (elf_file.section_indexes.versym) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .VERSYM }, .val = addr }, small);
        }

        // VERNEED + VERNEEDNUM
        if (elf_file.section_indexes.verneed) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .VERNEED }, .val = addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{
                .tag = .{ .dt = .VERNEEDNUM },
                .val = elf_file.verneed.verneed.items.len,
            }, small);
        }

        // VERDEF + VERDEFNUM
        if (elf_file.section_indexes.verdef) |shndx| {
            const addr = shdrs[shndx].addr;
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .VERDEF }, .val = addr }, small);
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .VERDEFNUM }, .val = elf_file.verdef.count() }, small);
        }

        // FLAGS
        if (dt.getFlags(elf_file)) |flags| {
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .FLAGS }, .val = flags }, small);
        }
        // FLAGS_1
        if (dt.getFlags1(elf_file)) |flags_1| {
            try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .FLAGS_1 }, .val = flags_1 }, small);
        }

        // DEBUG
        if (!elf_file.isEffectivelyDynLib()) try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .DEBUG }, .val = 0 }, small);

        // NULL
        try class32.write(elf.Elf64.Dyn, writer, .{ .tag = .{ .dt = .NULL }, .val = 0 }, small);
    }
};

pub const GotSection = struct {
    entries: std.ArrayList(Entry) = .empty,
    output_symtab_ctx: Elf.SymtabCtx = .{},
    tlsld_index: ?u32 = null,
    flags: Flags = .{},

    pub const Index = u32;

    const Flags = bitpack struct {
        needs_rela: bool = false,
        needs_tlsld: bool = false,
        /// Code uses the address of the table itself.
        needs_got_base: bool = false,
    };

    const Tag = enum {
        got,
        tlsld,
        tlsgd,
        gottp,
        tlsdesc,
    };

    const Entry = struct {
        tag: Tag,
        ref: Elf.Ref,
        cell_index: Index,

        /// Returns how many indexes in the GOT this entry uses.
        pub inline fn len(entry: Entry) usize {
            return switch (entry.tag) {
                .got, .gottp => 1,
                .tlsld, .tlsgd, .tlsdesc => 2,
            };
        }

        pub fn address(entry: Entry, elf_file: *Elf) i64 {
            const ptr_bytes = elf_file.archPtrWidthBytes();
            const shdr = &elf_file.sections.items(.shdr)[elf_file.section_indexes.got.?];
            return @as(i64, @intCast(shdr.addr)) + entry.cell_index * ptr_bytes;
        }
    };

    pub fn deinit(got: *GotSection, allocator: Allocator) void {
        got.entries.deinit(allocator);
    }

    fn allocateEntry(got: *GotSection, allocator: Allocator) !Index {
        try got.entries.ensureUnusedCapacity(allocator, 1);
        // TODO add free list
        const index = @as(Index, @intCast(got.entries.items.len));
        const entry = got.entries.addOneAssumeCapacity();
        const cell_index: Index = if (index > 0) blk: {
            const last = got.entries.items[index - 1];
            break :blk last.cell_index + @as(Index, @intCast(last.len()));
        } else 0;
        entry.* = .{ .tag = undefined, .ref = undefined, .cell_index = cell_index };
        return index;
    }

    pub fn addGotSymbol(got: *GotSection, ref: Elf.Ref, elf_file: *Elf) !Index {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = try got.allocateEntry(gpa);
        const entry = &got.entries.items[index];
        entry.tag = .got;
        entry.ref = ref;
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.has_got = true;
        if (symbol.flags.import or symbol.isIFunc(elf_file) or
            ((elf_file.isEffectivelyDynLib() or (elf_file.base.isExe() and comp.config.pie)) and !symbol.isAbs(elf_file)))
        {
            got.flags.needs_rela = true;
        }
        symbol.addExtra(.{ .got = index }, elf_file);
        return index;
    }

    pub fn addTlsLdSymbol(got: *GotSection, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        assert(got.flags.needs_tlsld);
        const index = try got.allocateEntry(gpa);
        const entry = &got.entries.items[index];
        entry.tag = .tlsld;
        entry.ref = .{ .index = 0, .file = 0 }; // unused
        got.flags.needs_rela = true;
        got.tlsld_index = index;
    }

    pub fn addTlsGdSymbol(got: *GotSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = try got.allocateEntry(gpa);
        const entry = &got.entries.items[index];
        entry.tag = .tlsgd;
        entry.ref = ref;
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.has_tlsgd = true;
        if (symbol.flags.import or elf_file.isEffectivelyDynLib()) got.flags.needs_rela = true;
        symbol.addExtra(.{ .tlsgd = index }, elf_file);
    }

    pub fn addGotTpSymbol(got: *GotSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = try got.allocateEntry(gpa);
        const entry = &got.entries.items[index];
        entry.tag = .gottp;
        entry.ref = ref;
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.has_gottp = true;
        if (symbol.flags.import or elf_file.isEffectivelyDynLib()) got.flags.needs_rela = true;
        symbol.addExtra(.{ .gottp = index }, elf_file);
    }

    pub fn addTlsDescSymbol(got: *GotSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = try got.allocateEntry(gpa);
        const entry = &got.entries.items[index];
        entry.tag = .tlsdesc;
        entry.ref = ref;
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.has_tlsdesc = true;
        got.flags.needs_rela = true;
        symbol.addExtra(.{ .tlsdesc = index }, elf_file);
    }

    pub fn size(got: GotSection, elf_file: *Elf) usize {
        var s: usize = 0;
        for (got.entries.items) |entry| {
            s += elf_file.archPtrWidthBytes() * entry.len();
        }
        return s;
    }

    pub fn write(got: GotSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const comp = elf_file.base.comp;
        const is_dyn_lib = elf_file.isEffectivelyDynLib();
        const apply_relocs = true; // TODO add user option for this

        for (got.entries.items) |entry| {
            const symbol = elf_file.symbol(entry.ref);
            switch (entry.tag) {
                .got => {
                    const value = blk: {
                        const value = symbol.?.address(.{ .plt = false }, elf_file);
                        if (symbol.?.flags.import) break :blk 0;
                        if (symbol.?.isIFunc(elf_file))
                            break :blk if (apply_relocs) value else 0;
                        if ((elf_file.isEffectivelyDynLib() or (elf_file.base.isExe() and comp.config.pie)) and
                            !symbol.?.isAbs(elf_file))
                        {
                            break :blk if (apply_relocs) value else 0;
                        }
                        break :blk value;
                    };
                    try writeInt(value, elf_file, writer);
                },
                .tlsld => {
                    try writeInt(if (is_dyn_lib) @as(i64, 0) else 1, elf_file, writer);
                    try writeInt(0, elf_file, writer);
                },
                .tlsgd => {
                    if (symbol.?.flags.import) {
                        try writeInt(0, elf_file, writer);
                        try writeInt(0, elf_file, writer);
                    } else {
                        try writeInt(if (is_dyn_lib) @as(i64, 0) else 1, elf_file, writer);
                        // The function that adds it to the module's block expects it that much
                        // lower on RISC-V.
                        const bias: i64 = if (elf_file.getTarget().cpu.arch.isRiscv()) 0x800 else 0;
                        const offset = symbol.?.address(.{}, elf_file) - elf_file.dtpAddress() - bias;
                        try writeInt(offset, elf_file, writer);
                    }
                },
                .gottp => {
                    if (symbol.?.flags.import) {
                        try writeInt(0, elf_file, writer);
                    } else if (is_dyn_lib) {
                        const offset = if (apply_relocs)
                            symbol.?.address(.{}, elf_file) - elf_file.tlsAddress()
                        else
                            0;
                        try writeInt(offset, elf_file, writer);
                    } else {
                        const offset = symbol.?.address(.{}, elf_file) - elf_file.tpAddress();
                        try writeInt(offset, elf_file, writer);
                    }
                },
                .tlsdesc => {
                    try writeInt(0, elf_file, writer);
                    const offset: i64 = if (apply_relocs and !symbol.?.flags.import)
                        symbol.?.address(.{}, elf_file) - elf_file.tlsAddress()
                    else
                        0;
                    try writeInt(offset, elf_file, writer);
                },
            }
        }
    }

    pub fn addRela(got: GotSection, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const is_dyn_lib = elf_file.isEffectivelyDynLib();
        const cpu_arch = elf_file.getTarget().cpu.arch;
        try elf_file.rela_dyn.ensureUnusedCapacity(gpa, got.numRela(elf_file));

        relocs_log.debug(".got", .{});

        for (got.entries.items) |entry| {
            const symbol = elf_file.symbol(entry.ref);
            const extra = if (symbol) |s| s.extra(elf_file) else null;

            switch (entry.tag) {
                .got => {
                    const offset: u64 = @intCast(symbol.?.gotAddress(elf_file));
                    if (symbol.?.flags.import) {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .sym = extra.?.dynamic,
                            .type = relocation.encode(.glob_dat, cpu_arch),
                            .target = symbol,
                        });
                        continue;
                    }
                    if (symbol.?.isIFunc(elf_file)) {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .type = relocation.encode(.irel, cpu_arch),
                            .addend = symbol.?.address(.{ .plt = false }, elf_file),
                            .target = symbol,
                        });
                        continue;
                    }
                    if ((elf_file.isEffectivelyDynLib() or (elf_file.base.isExe() and comp.config.pie)) and
                        !symbol.?.isAbs(elf_file))
                    {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .type = relocation.encode(.rel, cpu_arch),
                            .addend = symbol.?.address(.{ .plt = false }, elf_file),
                            .target = symbol,
                        });
                    }
                },

                .tlsld => {
                    if (is_dyn_lib) {
                        const offset: u64 = @intCast(entry.address(elf_file));
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .type = relocation.encode(.dtpmod, cpu_arch),
                        });
                    }
                },

                .tlsgd => {
                    const offset: u64 = @intCast(symbol.?.tlsGdAddress(elf_file));
                    if (symbol.?.flags.import) {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .sym = extra.?.dynamic,
                            .type = relocation.encode(.dtpmod, cpu_arch),
                            .target = symbol,
                        });
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset + elf_file.archPtrWidthBytes(),
                            .sym = extra.?.dynamic,
                            .type = relocation.encode(.dtpoff, cpu_arch),
                            .target = symbol,
                        });
                    } else if (is_dyn_lib) {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .sym = extra.?.dynamic,
                            .type = relocation.encode(.dtpmod, cpu_arch),
                            .target = symbol,
                        });
                    }
                },

                .gottp => {
                    const offset: u64 = @intCast(symbol.?.gotTpAddress(elf_file));
                    if (symbol.?.flags.import) {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .sym = extra.?.dynamic,
                            .type = relocation.encode(.tpoff, cpu_arch),
                            .target = symbol,
                        });
                    } else if (is_dyn_lib) {
                        elf_file.addRelaDynAssumeCapacity(.{
                            .offset = offset,
                            .type = relocation.encode(.tpoff, cpu_arch),
                            .addend = symbol.?.address(.{}, elf_file) - elf_file.tlsAddress(),
                            .target = symbol,
                        });
                    }
                },

                .tlsdesc => {
                    const offset: u64 = @intCast(symbol.?.tlsDescAddress(elf_file));
                    elf_file.addRelaDynAssumeCapacity(.{
                        .offset = offset,
                        .sym = if (symbol.?.flags.import) extra.?.dynamic else 0,
                        .type = relocation.encode(.tlsdesc, cpu_arch),
                        .addend = if (symbol.?.flags.import) 0 else symbol.?.address(.{}, elf_file) - elf_file.tlsAddress(),
                        .target = symbol,
                    });
                },
            }
        }
    }

    pub fn numRela(got: GotSection, elf_file: *Elf) usize {
        const comp = elf_file.base.comp;
        const is_dyn_lib = elf_file.isEffectivelyDynLib();
        var num: usize = 0;
        for (got.entries.items) |entry| {
            const symbol = elf_file.symbol(entry.ref);
            switch (entry.tag) {
                .got => if (symbol.?.flags.import or symbol.?.isIFunc(elf_file) or
                    ((elf_file.isEffectivelyDynLib() or (elf_file.base.isExe() and comp.config.pie)) and
                        !symbol.?.isAbs(elf_file)))
                {
                    num += 1;
                },

                .tlsld => if (is_dyn_lib) {
                    num += 1;
                },

                .tlsgd => if (symbol.?.flags.import) {
                    num += 2;
                } else if (is_dyn_lib) {
                    num += 1;
                },

                .gottp => if (symbol.?.flags.import or is_dyn_lib) {
                    num += 1;
                },

                .tlsdesc => num += 1,
            }
        }
        return num;
    }

    pub fn updateSymtabSize(got: *GotSection, elf_file: *Elf) void {
        got.output_symtab_ctx.nlocals = @as(u32, @intCast(got.entries.items.len));
        for (got.entries.items) |entry| {
            const symbol_name = if (elf_file.symbol(entry.ref)) |sym| sym.name(elf_file) else "";
            got.output_symtab_ctx.strsize += @as(u32, @intCast(symbol_name.len + @tagName(entry.tag).len)) + 1 + 1;
        }
    }

    pub fn writeSymtab(got: GotSection, elf_file: *Elf) void {
        for (got.entries.items, got.output_symtab_ctx.ilocal..) |entry, ilocal| {
            const symbol = elf_file.symbol(entry.ref);
            const symbol_name = if (symbol) |s| s.name(elf_file) else "";
            const st_name = @as(u32, @intCast(elf_file.strtab.items.len));
            elf_file.strtab.appendSliceAssumeCapacity(symbol_name);
            elf_file.strtab.appendAssumeCapacity('$');
            elf_file.strtab.appendSliceAssumeCapacity(@tagName(entry.tag));
            elf_file.strtab.appendAssumeCapacity(0);
            const st_value = entry.address(elf_file);
            const st_size: u64 = entry.len() * elf_file.archPtrWidthBytes();
            elf_file.symtab.items[ilocal] = .{
                .name = st_name,
                .info = .{ .type = .OBJECT, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = @intCast(elf_file.section_indexes.got.?),
                .value = @intCast(st_value),
                .size = st_size,
            };
        }
    }

    const Format = struct {
        got: GotSection,
        elf_file: *Elf,

        pub fn default(f: Format, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const got = f.got;
            const elf_file = f.elf_file;
            try writer.writeAll("GOT\n");
            for (got.entries.items) |entry| {
                const symbol = elf_file.symbol(entry.ref).?;
                try writer.print("  {d}@0x{x} => {f}@0x{x} ({s})\n", .{
                    entry.cell_index,
                    entry.address(elf_file),
                    entry.ref,
                    symbol.address(.{}, elf_file),
                    symbol.name(elf_file),
                });
            }
        }
    };

    pub fn fmt(got: GotSection, elf_file: *Elf) std.fmt.Alt(Format, Format.default) {
        return .{ .data = .{ .got = got, .elf_file = elf_file } };
    }
};

pub const PltSection = struct {
    symbols: std.ArrayList(Elf.Ref) = .empty,
    output_symtab_ctx: Elf.SymtabCtx = .{},

    pub fn deinit(plt: *PltSection, allocator: Allocator) void {
        plt.symbols.deinit(allocator);
    }

    pub fn addSymbol(plt: *PltSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = @as(u32, @intCast(plt.symbols.items.len));
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.has_plt = true;
        symbol.addExtra(.{ .plt = index }, elf_file);
        try plt.symbols.append(gpa, ref);
    }

    pub fn size(plt: PltSection, elf_file: *Elf) usize {
        const cpu_arch = elf_file.getTarget().cpu.arch;
        return preambleSize(cpu_arch) + plt.symbols.items.len * entrySize(elf_file);
    }

    pub fn preambleSize(cpu_arch: std.Target.Cpu.Arch) usize {
        return switch (cpu_arch) {
            .x86_64 => 32,
            .x86 => x86.plt_preamble_size,
            .arm, .thumb => arm.plt_preamble_size,
            .aarch64 => 8 * @sizeOf(u32),
            .riscv32, .riscv32be, .riscv64, .riscv64be => riscv64.plt_preamble_size,
            else => @panic("TODO implement preambleSize for this cpu arch"),
        };
    }

    pub fn entrySize(elf_file: *const Elf) usize {
        return switch (elf_file.getTarget().cpu.arch) {
            .x86_64 => 16,
            .x86 => if (elf_file.protectsPlt()) x86.plt_marked_entry_size else x86.plt_entry_size,
            .arm, .thumb => arm.plt_entry_size,
            .aarch64 => if (elf_file.protectsPlt()) 6 * @sizeOf(u32) else 4 * @sizeOf(u32),
            .riscv32, .riscv32be, .riscv64, .riscv64be => riscv64.plt_entry_size,
            else => @panic("TODO implement entrySize for this cpu arch"),
        };
    }

    pub fn write(plt: PltSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const cpu_arch = elf_file.getTarget().cpu.arch;
        switch (cpu_arch) {
            .x86_64 => try x86_64.write(plt, elf_file, writer),
            .aarch64 => try aarch64.write(plt, elf_file, writer),
            .riscv32, .riscv32be, .riscv64, .riscv64be => {
                const shdrs = elf_file.sections.items(.shdr);
                const plt_addr: i64 = @intCast(shdrs[elf_file.section_indexes.plt.?].addr);
                const got_plt_addr: i64 = @intCast(shdrs[elf_file.section_indexes.got_plt.?].addr);
                for (try riscv64.pltPreamble(got_plt_addr - plt_addr, elf_file.ptr_width == .p32)) |inst| try writer.writeInt(u32, inst, .little);
                for (plt.symbols.items) |ref| {
                    const sym = elf_file.symbol(ref).?;
                    const disp = @as(i64, @intCast(sym.gotPltAddress(elf_file))) - @as(i64, @intCast(sym.pltAddress(elf_file)));
                    for (try riscv64.pltEntry(disp, elf_file.ptr_width == .p32)) |inst| try writer.writeInt(u32, inst, .little);
                }
            },
            .x86 => {
                const pic = usesGotRegister(elf_file);
                const got = elf_file.gotAddress();
                try writer.writeAll(&x86.pltPreamble(try class32.wrap(got), pic));
                for (plt.symbols.items, 0..) |ref, i| {
                    const slot = elf_file.symbol(ref).?.gotPltAddress(elf_file);
                    const at = try class32.wrap(if (pic) slot - got else slot);
                    const start: u32 = @intCast(x86.plt_preamble_size + i * entrySize(elf_file));
                    if (elf_file.protectsPlt())
                        try writer.writeAll(&x86.pltMarkedEntry(at, pic, @intCast(i), start))
                    else
                        try writer.writeAll(&x86.pltEntry(at, pic, @intCast(i), start));
                }
            },
            .arm, .thumb => {
                const shdrs = elf_file.sections.items(.shdr);
                const plt_addr: i64 = @intCast(shdrs[elf_file.section_indexes.plt.?].addr);
                const got_plt_addr: i64 = @intCast(shdrs[elf_file.section_indexes.got_plt.?].addr);
                for (arm.pltPreamble(got_plt_addr - plt_addr)) |word| try writer.writeInt(u32, word, .little);
                for (plt.symbols.items) |ref| {
                    const sym = elf_file.symbol(ref).?;
                    const disp = sym.gotPltAddress(elf_file) - sym.pltAddress(elf_file);
                    for (arm.pltEntry(disp)) |word| try writer.writeInt(u32, word, .little);
                }
            },
            else => return error.UnsupportedCpuArch,
        }
    }

    pub fn addRela(plt: PltSection, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const cpu_arch = elf_file.getTarget().cpu.arch;
        try elf_file.rela_plt.ensureUnusedCapacity(gpa, plt.numRela());

        relocs_log.debug(".plt", .{});

        for (plt.symbols.items) |ref| {
            const sym = elf_file.symbol(ref).?;
            assert(sym.flags.import);
            const extra = sym.extra(elf_file);
            const r_offset: u64 = @intCast(sym.gotPltAddress(elf_file));
            const r_sym: u64 = extra.dynamic;
            const r_type = relocation.encode(.jump_slot, cpu_arch);

            relocs_log.debug("  {f}: [{x} => {d}({s})] + 0", .{
                relocation.fmtRelocType(r_type, cpu_arch),
                r_offset,
                r_sym,
                sym.name(elf_file),
            });

            elf_file.rela_plt.appendAssumeCapacity(.{
                .offset = r_offset,
                .info = .{ .type = @intCast(r_type), .sym = @intCast(r_sym) },
                .addend = 0,
            });
        }
    }

    pub fn numRela(plt: PltSection) usize {
        return plt.symbols.items.len;
    }

    pub fn updateSymtabSize(plt: *PltSection, elf_file: *Elf) void {
        plt.output_symtab_ctx.nlocals = @as(u32, @intCast(plt.symbols.items.len));
        for (plt.symbols.items) |ref| {
            const name = elf_file.symbol(ref).?.name(elf_file);
            plt.output_symtab_ctx.strsize += @as(u32, @intCast(name.len + "$plt".len)) + 1;
        }
    }

    pub fn writeSymtab(plt: PltSection, elf_file: *Elf) void {
        for (plt.symbols.items, plt.output_symtab_ctx.ilocal..) |ref, ilocal| {
            const sym = elf_file.symbol(ref).?;
            const st_name = @as(u32, @intCast(elf_file.strtab.items.len));
            elf_file.strtab.appendSliceAssumeCapacity(sym.name(elf_file));
            elf_file.strtab.appendSliceAssumeCapacity("$plt");
            elf_file.strtab.appendAssumeCapacity(0);
            elf_file.symtab.items[ilocal] = .{
                .name = st_name,
                .info = .{ .type = .FUNC, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = @intCast(elf_file.section_indexes.plt.?),
                .value = @intCast(sym.pltAddress(elf_file)),
                .size = entrySize(elf_file),
            };
        }
    }

    const Format = struct {
        plt: PltSection,
        elf_file: *Elf,

        pub fn default(f: Format, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const plt = f.plt;
            const elf_file = f.elf_file;
            try writer.writeAll("PLT\n");
            for (plt.symbols.items, 0..) |ref, i| {
                const symbol = elf_file.symbol(ref).?;
                try writer.print("  {d}@0x{x} => {f}@0x{x} ({s})\n", .{
                    i,
                    symbol.pltAddress(elf_file),
                    ref,
                    symbol.address(.{}, elf_file),
                    symbol.name(elf_file),
                });
            }
        }
    };

    pub fn fmt(plt: PltSection, elf_file: *Elf) std.fmt.Alt(Format, Format.default) {
        return .{ .data = .{ .plt = plt, .elf_file = elf_file } };
    }

    const x86_64 = struct {
        fn write(plt: PltSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
            dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
            const shdrs = elf_file.sections.items(.shdr);
            const plt_addr = shdrs[elf_file.section_indexes.plt.?].addr;
            const got_plt_addr = shdrs[elf_file.section_indexes.got_plt.?].addr;
            var preamble = [_]u8{
                0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                0x41, 0x53, // push r11
                0xff, 0x35, 0x00, 0x00, 0x00, 0x00, // push qword ptr [rip] -> .got.plt[1]
                0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp qword ptr [rip] -> .got.plt[2]
            };
            var disp = @as(i64, @intCast(got_plt_addr + 8)) - @as(i64, @intCast(plt_addr + 8)) - 4;
            mem.writeInt(i32, preamble[8..][0..4], @as(i32, @intCast(disp)), .little);
            disp = @as(i64, @intCast(got_plt_addr + 16)) - @as(i64, @intCast(plt_addr + 14)) - 4;
            mem.writeInt(i32, preamble[14..][0..4], @as(i32, @intCast(disp)), .little);
            try writer.writeAll(&preamble);
            try writer.splatByteAll(0xcc, preambleSize(.x86_64) - preamble.len);

            for (plt.symbols.items, 0..) |ref, i| {
                const sym = elf_file.symbol(ref).?;
                const target_addr = sym.gotPltAddress(elf_file);
                const source_addr = sym.pltAddress(elf_file);
                disp = @as(i64, @intCast(target_addr)) - @as(i64, @intCast(source_addr + 12)) - 4;
                var entry = [_]u8{
                    0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                    0x41, 0xbb, 0x00, 0x00, 0x00, 0x00, // mov r11d, N
                    0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp qword ptr [rip] -> .got.plt[N]
                };
                mem.writeInt(i32, entry[6..][0..4], @as(i32, @intCast(i)), .little);
                mem.writeInt(i32, entry[12..][0..4], @as(i32, @intCast(disp)), .little);
                try writer.writeAll(&entry);
            }
        }
    };

    const aarch64 = struct {
        fn write(plt: PltSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
            dev.checkAny(&.{ .llvm_backend, .aarch64_backend });
            {
                const shdrs = elf_file.sections.items(.shdr);
                const plt_addr: i64 = @intCast(shdrs[elf_file.section_indexes.plt.?].addr);
                const got_plt_addr: i64 = @intCast(shdrs[elf_file.section_indexes.got_plt.?].addr);
                // TODO: relax if possible
                // .got.plt[2]
                const pages = try util.calcNumberOfPages(plt_addr + 8, got_plt_addr + 16);
                const ldr_off: u12 = @truncate(@as(u64, @bitCast(got_plt_addr + 16)));
                const add_off: u12 = @truncate(@as(u64, @bitCast(got_plt_addr + 16)));

                const preamble = [_]util.encoding.Instruction{
                    .hint(34), // bti c: the slots lead here at first
                    .stp(.x16, .x30, .{ .pre_index = .{ .base = .sp, .index = -16 } }),
                    .adrp(.x16, pages << 12),
                    .ldr(.x17, .{ .unsigned_offset = .{ .base = .x16, .offset = ldr_off } }),
                    .add(.x16, .x16, .{ .immediate = add_off }),
                    .br(.x17),
                    .nop(),
                    .nop(),
                };
                comptime assert(preamble.len == 8);
                for (preamble) |inst| try writer.writeInt(util.encoding.Instruction.Backing, @bitCast(inst), .little);
            }

            for (plt.symbols.items) |ref| {
                const sym = elf_file.symbol(ref).?;
                const target_addr = sym.gotPltAddress(elf_file);
                const source_addr = sym.pltAddress(elf_file);
                const marked = elf_file.protectsPlt();
                const pages = try util.calcNumberOfPages(if (marked) source_addr + 4 else source_addr, target_addr);
                const ldr_off: u12 = @truncate(@as(u64, @bitCast(target_addr)));
                const add_off: u12 = @truncate(@as(u64, @bitCast(target_addr)));
                const insts = [_]util.encoding.Instruction{
                    .adrp(.x16, pages << 12),
                    .ldr(.x17, .{ .unsigned_offset = .{ .base = .x16, .offset = ldr_off } }),
                    .add(.x16, .x16, .{ .immediate = add_off }),
                    .br(.x17),
                };
                comptime assert(insts.len == 4);
                // A pointer to the function may lead here, and so may a thunk.
                const bti: util.encoding.Instruction = .hint(34);
                const nop: util.encoding.Instruction = .nop();
                if (marked) try writer.writeInt(util.encoding.Instruction.Backing, @bitCast(bti), .little);
                for (insts) |inst| try writer.writeInt(util.encoding.Instruction.Backing, @bitCast(inst), .little);
                if (marked) try writer.writeInt(util.encoding.Instruction.Backing, @bitCast(nop), .little);
            }
        }

        const util = @import("../aarch64.sig");
    };
};

pub const GotPltSection = struct {
    pub fn preambleSize(elf_file: *const Elf) usize {
        return 3 * @as(usize, elf_file.ptrWidthBytes());
    }

    pub fn size(got_plt: GotPltSection, elf_file: *Elf) usize {
        _ = got_plt;
        return preambleSize(elf_file) + elf_file.plt.symbols.items.len * elf_file.ptrWidthBytes();
    }

    pub fn write(got_plt: GotPltSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        _ = got_plt;
        {
            // [0]: _DYNAMIC
            const symbol = elf_file.linkerDefinedPtr().?.dynamicSymbol(elf_file).?;
            try writeInt(symbol.address(.{}, elf_file), elf_file, writer);
        }
        // [1]: 0x0
        // [2]: 0x0
        try writeInt(0, elf_file, writer);
        try writeInt(0, elf_file, writer);
        if (elf_file.section_indexes.plt) |shndx| {
            const plt_addr: i64 = @intCast(elf_file.sections.items(.shdr)[shndx].addr);
            for (elf_file.plt.symbols.items) |ref| {
                // [N]: .plt, or the second instruction of the entry
                try writeInt(if (elf_file.getTarget().cpu.arch == .x86)
                    elf_file.symbol(ref).?.pltAddress(elf_file) + @as(i64, if (elf_file.protectsPlt()) x86.plt_marked_lazy_offset else x86.plt_lazy_offset)
                else
                    plt_addr, elf_file, writer);
            }
        }
    }
};

pub const PltGotSection = struct {
    symbols: std.ArrayList(Elf.Ref) = .empty,
    output_symtab_ctx: Elf.SymtabCtx = .{},

    pub fn deinit(plt_got: *PltGotSection, allocator: Allocator) void {
        plt_got.symbols.deinit(allocator);
    }

    pub fn addSymbol(plt_got: *PltGotSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = @as(u32, @intCast(plt_got.symbols.items.len));
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.has_pltgot = true;
        symbol.addExtra(.{ .plt_got = index }, elf_file);
        try plt_got.symbols.append(gpa, ref);
    }

    pub fn size(plt_got: PltGotSection, elf_file: *Elf) usize {
        return plt_got.symbols.items.len * entrySize(elf_file);
    }

    pub fn entrySize(elf_file: *const Elf) usize {
        return switch (elf_file.getTarget().cpu.arch) {
            .x86_64 => 16,
            .x86 => if (elf_file.protectsPlt()) x86.plt_got_marked_entry_size else x86.plt_got_entry_size,
            .arm, .thumb => arm.plt_entry_size,
            .aarch64 => 4 * @sizeOf(u32),
            .riscv32, .riscv32be, .riscv64, .riscv64be => riscv64.plt_entry_size,
            else => @panic("TODO implement PltGotSection.entrySize for this arch"),
        };
    }

    pub fn write(plt_got: PltGotSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const cpu_arch = elf_file.getTarget().cpu.arch;
        switch (cpu_arch) {
            .x86_64 => try x86_64.write(plt_got, elf_file, writer),
            .aarch64 => try aarch64.write(plt_got, elf_file, writer),
            .riscv32, .riscv32be, .riscv64, .riscv64be => for (plt_got.symbols.items) |ref| {
                const sym = elf_file.symbol(ref).?;
                const disp = @as(i64, @intCast(sym.gotAddress(elf_file))) - @as(i64, @intCast(sym.pltGotAddress(elf_file)));
                for (try riscv64.pltEntry(disp, elf_file.ptr_width == .p32)) |inst| try writer.writeInt(u32, inst, .little);
            },
            .x86 => {
                const pic = usesGotRegister(elf_file);
                const got = elf_file.gotAddress();
                for (plt_got.symbols.items) |ref| {
                    const slot = elf_file.symbol(ref).?.gotAddress(elf_file);
                    const at = try class32.wrap(if (pic) slot - got else slot);
                    if (elf_file.protectsPlt())
                        try writer.writeAll(&x86.pltGotMarkedEntry(at, pic))
                    else
                        try writer.writeAll(&x86.pltGotEntry(at, pic));
                }
            },
            .arm, .thumb => for (plt_got.symbols.items) |ref| {
                const sym = elf_file.symbol(ref).?;
                const disp = sym.gotAddress(elf_file) - sym.pltGotAddress(elf_file);
                for (arm.pltEntry(disp)) |word| try writer.writeInt(u32, word, .little);
            },
            else => return error.UnsupportedCpuArch,
        }
    }

    pub fn updateSymtabSize(plt_got: *PltGotSection, elf_file: *Elf) void {
        plt_got.output_symtab_ctx.nlocals = @as(u32, @intCast(plt_got.symbols.items.len));
        for (plt_got.symbols.items) |ref| {
            const name = elf_file.symbol(ref).?.name(elf_file);
            plt_got.output_symtab_ctx.strsize += @as(u32, @intCast(name.len + "$pltgot".len)) + 1;
        }
    }

    pub fn writeSymtab(plt_got: PltGotSection, elf_file: *Elf) void {
        for (plt_got.symbols.items, plt_got.output_symtab_ctx.ilocal..) |ref, ilocal| {
            const sym = elf_file.symbol(ref).?;
            const st_name = @as(u32, @intCast(elf_file.strtab.items.len));
            elf_file.strtab.appendSliceAssumeCapacity(sym.name(elf_file));
            elf_file.strtab.appendSliceAssumeCapacity("$pltgot");
            elf_file.strtab.appendAssumeCapacity(0);
            elf_file.symtab.items[ilocal] = .{
                .name = st_name,
                .info = .{ .type = .FUNC, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = @intCast(elf_file.section_indexes.plt_got.?),
                .value = @intCast(sym.pltGotAddress(elf_file)),
                .size = entrySize(elf_file),
            };
        }
    }

    const x86_64 = struct {
        pub fn write(plt_got: PltGotSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
            dev.checkAny(&.{ .llvm_backend, .x86_64_backend });
            for (plt_got.symbols.items) |ref| {
                const sym = elf_file.symbol(ref).?;
                const target_addr = sym.gotAddress(elf_file);
                const source_addr = sym.pltGotAddress(elf_file);
                const disp = @as(i64, @intCast(target_addr)) - @as(i64, @intCast(source_addr + 6)) - 4;
                var entry = [_]u8{
                    0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                    0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp qword ptr [rip] -> .got[N]
                    0xcc, 0xcc, 0xcc, 0xcc, 0xcc, 0xcc,
                };
                mem.writeInt(i32, entry[6..][0..4], @as(i32, @intCast(disp)), .little);
                try writer.writeAll(&entry);
            }
        }
    };

    const aarch64 = struct {
        fn write(plt_got: PltGotSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
            dev.checkAny(&.{ .llvm_backend, .aarch64_backend });
            for (plt_got.symbols.items) |ref| {
                const sym = elf_file.symbol(ref).?;
                const target_addr = sym.gotAddress(elf_file);
                const source_addr = sym.pltGotAddress(elf_file);
                const pages = try util.calcNumberOfPages(source_addr + 4, target_addr);
                const off: u12 = @truncate(@as(u64, @bitCast(target_addr)));
                const insts = [_]util.encoding.Instruction{
                    .hint(34), // bti c
                    .adrp(.x16, pages << 12),
                    .ldr(.x17, .{ .unsigned_offset = .{ .base = .x16, .offset = off } }),
                    .br(.x17),
                };
                comptime assert(insts.len == 4);
                for (insts) |inst| try writer.writeInt(util.encoding.Instruction.Backing, @bitCast(inst), .little);
            }
        }

        const util = @import("../aarch64.sig");
    };
};

pub const CopyRelSection = struct {
    symbols: std.ArrayList(Elf.Ref) = .empty,

    pub fn deinit(copy_rel: *CopyRelSection, allocator: Allocator) void {
        copy_rel.symbols.deinit(allocator);
    }

    pub fn addSymbol(copy_rel: *CopyRelSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = @as(u32, @intCast(copy_rel.symbols.items.len));
        const symbol = elf_file.symbol(ref).?;
        symbol.flags.import = true;
        symbol.flags.@"export" = true;
        symbol.flags.has_copy_rel = true;
        symbol.flags.weak = false;
        symbol.addExtra(.{ .copy_rel = index }, elf_file);
        try copy_rel.symbols.append(gpa, ref);

        const shared_object = symbol.file(elf_file).?.shared_object;
        if (shared_object.aliases == null) {
            try shared_object.initSymbolAliases(elf_file);
        }

        const aliases = shared_object.symbolAliases(ref.index, elf_file);
        for (aliases) |alias| {
            if (alias == ref.index) continue;
            const alias_sym = &shared_object.symbols.items[alias];
            alias_sym.flags.import = true;
            alias_sym.flags.@"export" = true;
            alias_sym.flags.has_copy_rel = true;
            alias_sym.flags.needs_copy_rel = true;
            alias_sym.flags.weak = false;
            try elf_file.dynsym.addSymbol(.{ .index = alias, .file = shared_object.index }, elf_file);
        }
    }

    pub fn updateSectionSize(copy_rel: CopyRelSection, shndx: u32, elf_file: *Elf) !void {
        const shdr = &elf_file.sections.items(.shdr)[shndx];
        for (copy_rel.symbols.items) |ref| {
            const symbol = elf_file.symbol(ref).?;
            const shared_object = symbol.file(elf_file).?.shared_object;
            const alignment = try symbol.dsoAlignment(elf_file);
            symbol.value = @intCast(mem.alignForward(u64, shdr.size, alignment));
            shdr.addralign = @max(shdr.addralign, alignment);
            shdr.size = @as(u64, @intCast(symbol.value)) + symbol.elfSym(elf_file).size;

            const aliases = shared_object.symbolAliases(ref.index, elf_file);
            for (aliases) |alias| {
                if (alias == ref.index) continue;
                const alias_sym = &shared_object.symbols.items[alias];
                alias_sym.value = symbol.value;
            }
        }
    }

    pub fn addRela(copy_rel: CopyRelSection, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const cpu_arch = elf_file.getTarget().cpu.arch;
        try elf_file.rela_dyn.ensureUnusedCapacity(gpa, copy_rel.numRela());

        relocs_log.debug(".copy.rel", .{});

        for (copy_rel.symbols.items) |ref| {
            const sym = elf_file.symbol(ref).?;
            assert(sym.flags.import and sym.flags.has_copy_rel);
            const extra = sym.extra(elf_file);
            elf_file.addRelaDynAssumeCapacity(.{
                .offset = @intCast(sym.address(.{}, elf_file)),
                .sym = extra.dynamic,
                .type = relocation.encode(.copy, cpu_arch),
            });
        }
    }

    pub fn numRela(copy_rel: CopyRelSection) usize {
        return copy_rel.symbols.items.len;
    }
};

pub const DynsymSection = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        /// Ref of the symbol which gets privilege of getting a dynamic treatment
        ref: Elf.Ref,
        /// Offset into .dynstrtab
        off: u32,
        /// `GnuHashSection.hasher` of the name.
        hash: u32,
    };

    pub fn deinit(dynsym: *DynsymSection, allocator: Allocator) void {
        dynsym.entries.deinit(allocator);
    }

    pub fn addSymbol(dynsym: *DynsymSection, ref: Elf.Ref, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const index = @as(u32, @intCast(dynsym.entries.items.len + 1));
        const sym = elf_file.symbol(ref).?;
        sym.flags.has_dynamic = true;
        sym.addExtra(.{ .dynamic = index }, elf_file);
        const name = sym.name(elf_file);
        // Versions are kept in their own sections.
        const base_name = if (versions.VersionedName.parse(name)) |versioned| versioned.base else name;
        const off = try elf_file.insertDynString(base_name);
        try dynsym.entries.append(gpa, .{
            .ref = ref,
            .off = off,
            .hash = GnuHashSection.hasher(elf_file.getDynString(off)),
        });
    }

    pub fn sort(dynsym: *DynsymSection, elf_file: *Elf) void {
        const Sort = struct {
            pub fn lessThan(ctx: *Elf, lhs: Entry, rhs: Entry) bool {
                const lhs_sym = ctx.symbol(lhs.ref).?;
                const rhs_sym = ctx.symbol(rhs.ref).?;

                if (lhs_sym.flags.@"export" != rhs_sym.flags.@"export") {
                    return rhs_sym.flags.@"export";
                }

                const nbuckets = ctx.gnu_hash.num_buckets;
                const lhs_hash = lhs.hash % nbuckets;
                const rhs_hash = rhs.hash % nbuckets;

                if (lhs_hash == rhs_hash)
                    return lhs_sym.extra(ctx).dynamic < rhs_sym.extra(ctx).dynamic;
                return lhs_hash < rhs_hash;
            }
        };

        var num_exports: u32 = 0;
        for (dynsym.entries.items) |entry| {
            const sym = elf_file.symbol(entry.ref).?;
            if (sym.flags.@"export") num_exports += 1;
        }

        elf_file.gnu_hash.num_buckets = @divTrunc(num_exports, GnuHashSection.load_factor) + 1;

        std.mem.sort(Entry, dynsym.entries.items, elf_file, Sort.lessThan);

        for (dynsym.entries.items, 1..) |entry, index| {
            const sym = elf_file.symbol(entry.ref).?;
            var extra = sym.extra(elf_file);
            extra.dynamic = @as(u32, @intCast(index));
            sym.setExtra(extra, elf_file);
        }
    }

    pub fn size(dynsym: DynsymSection, elf_file: *const Elf) usize {
        return dynsym.count() * class32.size(elf.Elf64.Sym, elf_file.ptr_width == .p32);
    }

    pub fn count(dynsym: DynsymSection) u32 {
        return @as(u32, @intCast(dynsym.entries.items.len + 1));
    }

    pub fn write(dynsym: DynsymSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const small = elf_file.ptr_width == .p32;
        try class32.write(elf.Elf64.Sym, writer, Elf.null_sym, small);
        for (dynsym.entries.items) |entry| {
            const sym = elf_file.symbol(entry.ref).?;
            var out_sym: elf.Elf64.Sym = Elf.null_sym;
            sym.setOutputSym(elf_file, &out_sym);
            out_sym.name = entry.off;
            try class32.write(elf.Elf64.Sym, writer, out_sym, small);
        }
    }
};

pub const HashSection = struct {
    buffer: std.ArrayList(u8) = .empty,

    pub fn deinit(hs: *HashSection, allocator: Allocator) void {
        hs.buffer.deinit(allocator);
    }

    pub fn generate(hs: *HashSection, elf_file: *Elf) !void {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const nsyms = elf_file.dynsym.count();

        var buckets = try gpa.alloc(u32, nsyms);
        defer gpa.free(buckets);
        @memset(buckets, 0);

        var chains = try gpa.alloc(u32, nsyms);
        defer gpa.free(chains);
        @memset(chains, 0);

        for (elf_file.dynsym.entries.items, 1..) |entry, i| {
            const name = elf_file.getDynString(entry.off);
            const hash = hasher(name) % buckets.len;
            chains[@as(u32, @intCast(i))] = buckets[hash];
            buckets[hash] = @as(u32, @intCast(i));
        }

        try hs.buffer.ensureTotalCapacityPrecise(gpa, (2 + nsyms * 2) * 4);
        var w: std.Io.Writer = .fixed(hs.buffer.unusedCapacitySlice());
        w.writeInt(u32, @as(u32, @intCast(nsyms)), .little) catch unreachable;
        w.writeInt(u32, @as(u32, @intCast(nsyms)), .little) catch unreachable;
        w.writeAll(@ptrCast(buckets)) catch unreachable;
        w.writeAll(@ptrCast(chains)) catch unreachable;
        hs.buffer.items.len += w.end;
    }

    pub inline fn size(hs: HashSection) usize {
        return hs.buffer.items.len;
    }

    pub fn hasher(name: [:0]const u8) u32 {
        var h: u32 = 0;
        var g: u32 = 0;
        for (name) |c| {
            h = (h << 4) + c;
            g = h & 0xf0000000;
            if (g > 0) h ^= g >> 24;
            h &= ~g;
        }
        return h;
    }
};

pub const GnuHashSection = struct {
    num_buckets: u32 = 0,
    num_bloom: u32 = 1,
    num_exports: u32 = 0,
    /// The size of a word of the filter: that of an address.
    word_bits: u32 = 64,

    pub const load_factor = 8;
    pub const header_size = 16;
    pub const bloom_shift = 26;

    fn getExports(elf_file: *Elf) []const DynsymSection.Entry {
        const start = for (elf_file.dynsym.entries.items, 0..) |entry, i| {
            const sym = elf_file.symbol(entry.ref).?;
            if (sym.flags.@"export") break i;
        } else elf_file.dynsym.entries.items.len;
        return elf_file.dynsym.entries.items[start..];
    }

    inline fn bitCeil(x: u64) u64 {
        if (@popCount(x) == 1) return x;
        return @as(u64, @intCast(@as(u128, 1) << (64 - @clz(x))));
    }

    pub fn calcSize(hash: *GnuHashSection, elf_file: *Elf) !void {
        hash.num_exports = @as(u32, @intCast(getExports(elf_file).len));
        hash.word_bits = @as(u32, elf_file.ptrWidthBytes()) * 8;
        if (hash.num_exports > 0) {
            const num_bits = hash.num_exports * 12;
            hash.num_bloom = @as(u32, @intCast(bitCeil(@divTrunc(num_bits, hash.word_bits))));
        }
    }

    pub fn size(hash: GnuHashSection) usize {
        return header_size + hash.num_bloom * (hash.word_bits / 8) + hash.num_buckets * 4 + hash.num_exports * 4;
    }

    pub fn write(hash: GnuHashSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const exports = getExports(elf_file);
        const export_off = elf_file.dynsym.count() - hash.num_exports;

        try writer.writeInt(u32, hash.num_buckets, .little);
        try writer.writeInt(u32, export_off, .little);
        try writer.writeInt(u32, hash.num_bloom, .little);
        try writer.writeInt(u32, bloom_shift, .little);

        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const hashes = try gpa.alloc(u32, exports.len);
        defer gpa.free(hashes);
        const indices = try gpa.alloc(u32, exports.len);
        defer gpa.free(indices);

        // Compose and write the bloom filter
        const bloom = try gpa.alloc(u64, hash.num_bloom);
        defer gpa.free(bloom);
        @memset(bloom, 0);

        for (exports, 0..) |entry, i| {
            const h = entry.hash;
            hashes[i] = h;
            indices[i] = h % hash.num_buckets;
            const idx = @divTrunc(h, hash.word_bits) % hash.num_bloom;
            bloom[idx] |= @as(u64, 1) << @as(u6, @intCast(h % hash.word_bits));
            bloom[idx] |= @as(u64, 1) << @as(u6, @intCast((h >> bloom_shift) % hash.word_bits));
        }

        if (hash.word_bits == 32) {
            for (bloom) |word| try writer.writeInt(u32, @intCast(word), .little);
        } else {
            try writer.writeSliceEndian(u64, bloom, .little);
        }

        // Fill in the hash bucket indices
        const buckets = try gpa.alloc(u32, hash.num_buckets);
        defer gpa.free(buckets);
        @memset(buckets, 0);

        for (0..hash.num_exports) |i| {
            if (buckets[indices[i]] == 0) {
                buckets[indices[i]] = @as(u32, @intCast(i + export_off));
            }
        }

        try writer.writeSliceEndian(u32, buckets, .little);

        // Finally, write the hash table
        const table = try gpa.alloc(u32, hash.num_exports);
        defer gpa.free(table);
        @memset(table, 0);

        for (0..hash.num_exports) |i| {
            const h = hashes[i];
            if (i == exports.len - 1 or indices[i] != indices[i + 1]) {
                table[i] = h | 1;
            } else {
                table[i] = h & ~@as(u32, 1);
            }
        }

        try writer.writeSliceEndian(u32, table, .little);
    }

    pub fn hasher(name: [:0]const u8) u32 {
        var h: u32 = 5381;
        for (name) |c| {
            h = (h << 5) +% h +% c;
        }
        return h;
    }
};

pub const VerneedSection = struct {
    verneed: std.ArrayList(elf.Elf64.Verneed) = .empty,
    vernaux: std.ArrayList(elf.Vernaux) = .empty,
    index: elf.Versym = .{ .VERSION = elf.Versym.GLOBAL.VERSION + 1, .HIDDEN = false },

    pub fn deinit(vern: *VerneedSection, allocator: Allocator) void {
        vern.verneed.deinit(allocator);
        vern.vernaux.deinit(allocator);
    }

    pub fn generate(vern: *VerneedSection, elf_file: *Elf) !void {
        const dynsyms = elf_file.dynsym.entries.items;
        var versyms = elf_file.versym.items;

        const VersionedSymbol = struct {
            /// Index in the output version table
            index: usize,
            /// Index of the defining this symbol version shared object file
            shared_object: File.Index,
            /// Version index
            version_index: elf.Versym,

            fn soname(this: @This(), ctx: *Elf) []const u8 {
                const shared_object = ctx.file(this.shared_object).?.shared_object;
                return shared_object.soname();
            }

            fn versionString(this: @This(), ctx: *Elf) [:0]const u8 {
                const shared_object = ctx.file(this.shared_object).?.shared_object;
                return shared_object.versionString(this.version_index);
            }

            pub fn lessThan(ctx: *Elf, lhs: @This(), rhs: @This()) bool {
                if (lhs.shared_object == rhs.shared_object)
                    return @as(u16, @bitCast(lhs.version_index)) < @as(u16, @bitCast(rhs.version_index));
                return mem.lessThan(u8, lhs.soname(ctx), rhs.soname(ctx));
            }
        };

        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        var verneed: std.ArrayList(VersionedSymbol) = .empty;
        defer verneed.deinit(gpa);
        try verneed.ensureTotalCapacity(gpa, dynsyms.len);

        for (dynsyms, 1..) |entry, i| {
            const symbol = elf_file.symbol(entry.ref).?;
            if (Elf.needsVersion(symbol, elf_file)) {
                const shared_object = symbol.file(elf_file).?.shared_object;
                verneed.appendAssumeCapacity(.{
                    .index = i,
                    .shared_object = shared_object.index,
                    .version_index = symbol.version_index,
                });
            }
        }

        mem.sort(VersionedSymbol, verneed.items, elf_file, VersionedSymbol.lessThan);

        if (elf_file.version_script) |script| {
            // Versions that this file defines come first.
            vern.index.VERSION = @intCast(VersionScript.first_version_index + script.versions.items.len);
        }

        var last = verneed.items[0];
        var last_verneed = try vern.addVerneed(last.soname(elf_file), elf_file);
        var last_vernaux = try vern.addVernaux(last_verneed, last.versionString(elf_file), elf_file);
        versyms[last.index] = @bitCast(last_vernaux.other);

        for (verneed.items[1..]) |ver| {
            if (ver.shared_object == last.shared_object) {
                if (ver.version_index != last.version_index) {
                    last_vernaux = try vern.addVernaux(last_verneed, ver.versionString(elf_file), elf_file);
                }
            } else {
                last_verneed = try vern.addVerneed(ver.soname(elf_file), elf_file);
                last_vernaux = try vern.addVernaux(last_verneed, ver.versionString(elf_file), elf_file);
            }
            last = ver;
            versyms[ver.index] = @bitCast(last_vernaux.other);
        }

        // Fixup offsets
        var count: usize = 0;
        var verneed_off: u32 = 0;
        var vernaux_off: u32 = @as(u32, @intCast(vern.verneed.items.len)) * @sizeOf(elf.Elf64.Verneed);
        for (vern.verneed.items, 0..) |*vsym, vsym_i| {
            if (vsym_i < vern.verneed.items.len - 1) vsym.next = @sizeOf(elf.Elf64.Verneed);
            vsym.aux = vernaux_off - verneed_off;
            var inner_off: u32 = 0;
            for (vern.vernaux.items[count..][0..vsym.cnt], 0..) |*vaux, vaux_i| {
                if (vaux_i < vsym.cnt - 1) vaux.next = @sizeOf(elf.Vernaux);
                inner_off += @sizeOf(elf.Vernaux);
            }
            vernaux_off += inner_off;
            verneed_off += @sizeOf(elf.Elf64.Verneed);
            count += vsym.cnt;
        }
    }

    fn addVerneed(vern: *VerneedSection, soname: []const u8, elf_file: *Elf) !*elf.Elf64.Verneed {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const sym = try vern.verneed.addOne(gpa);
        sym.* = .{
            .version = 1,
            .cnt = 0,
            .file = try elf_file.insertDynString(soname),
            .aux = 0,
            .next = 0,
        };
        return sym;
    }

    fn addVernaux(
        vern: *VerneedSection,
        verneed_sym: *elf.Elf64.Verneed,
        version: [:0]const u8,
        elf_file: *Elf,
    ) !elf.Vernaux {
        const comp = elf_file.base.comp;
        const gpa = comp.gpa;
        const sym = try vern.vernaux.addOne(gpa);
        sym.* = .{
            .hash = HashSection.hasher(version),
            .flags = 0,
            .other = @bitCast(vern.index),
            .name = try elf_file.insertDynString(version),
            .next = 0,
        };
        verneed_sym.cnt += 1;
        vern.index.VERSION += 1;
        return sym.*;
    }

    pub fn size(vern: VerneedSection) usize {
        return vern.verneed.items.len * @sizeOf(elf.Elf64.Verneed) + vern.vernaux.items.len * @sizeOf(elf.Vernaux);
    }

    pub fn write(vern: VerneedSection, writer: *std.Io.Writer) !void {
        try writer.writeSliceEndian(elf.Elf64.Verneed, vern.verneed.items, .little);
        try writer.writeSliceEndian(elf.Vernaux, vern.vernaux.items, .little);
    }
};

pub const GroupSection = struct {
    shndx: u32,
    cg_ref: Elf.Ref,

    fn group(cgs: GroupSection, elf_file: *Elf) *Elf.Group {
        const cg_file = elf_file.file(cgs.cg_ref.file).?;
        return cg_file.object.group(cgs.cg_ref.index);
    }

    pub fn symbol(cgs: GroupSection, elf_file: *Elf) *Symbol {
        const cg = cgs.group(elf_file);
        const object = cg.file(elf_file).object;
        const shdr = object.shdrs.items[cg.shndx];
        return &object.symbols.items[shdr.info];
    }

    pub fn size(cgs: GroupSection, elf_file: *Elf) usize {
        const cg = cgs.group(elf_file);
        const members = cg.members(elf_file);
        return (members.len + 1) * @sizeOf(u32);
    }

    pub fn write(cgs: GroupSection, elf_file: *Elf, writer: *std.Io.Writer) !void {
        const cg = cgs.group(elf_file);
        const object = cg.file(elf_file).object;
        const members = cg.members(elf_file);
        try writer.writeInt(u32, if (cg.is_comdat) elf.GRP_COMDAT else 0, .little);
        for (members) |shndx| {
            const shdr = object.shdrs.items[shndx];
            switch (shdr.type) {
                .REL, .RELA => {
                    const atom_index = object.atoms_indexes.items[shdr.info];
                    const atom = object.atom(atom_index).?;
                    const rela_shndx = for (elf_file.sections.items(.shdr), 0..) |rela_shdr, rela_shndx| {
                        if (rela_shdr.type == shdr.type and
                            atom.output_section_index == rela_shdr.info)
                            break rela_shndx;
                    } else unreachable;
                    try writer.writeInt(u32, @intCast(rela_shndx), .little);
                },
                else => {
                    const atom_index = object.atoms_indexes.items[shndx];
                    const atom = object.atom(atom_index).?;
                    try writer.writeInt(u32, atom.output_section_index, .little);
                },
            }
        }
    }
};

/// Position-independent code of 32-bit x86 has the address of the global offset table in `%ebx`.
fn usesGotRegister(elf_file: *Elf) bool {
    return elf_file.isEffectivelyDynLib() or elf_file.base.comp.config.pie;
}

fn writeInt(value: anytype, elf_file: *Elf, writer: *std.Io.Writer) !void {
    const entry_size = elf_file.archPtrWidthBytes();
    const target = elf_file.getTarget();
    const endian = target.cpu.arch.endian();
    switch (entry_size) {
        2 => try writer.writeInt(i16, @intCast(value), endian),
        4 => try writer.writeInt(u32, try class32.wrap(value), endian),
        8 => try writer.writeInt(i64, value, endian),
        else => unreachable,
    }
}

const assert = std.safety.assert;
const builtin = @import("builtin");
const dev = @import("../../dev.sig");
const elf = std.elf;
const math = std.math;
const mem = std.mem;
const log = std.log.scoped(.link);
const relocs_log = std.log.scoped(.link_relocs);
const relocation = @import("relocation.sig");
const std = @import("std");

const Allocator = std.mem.Allocator;
const Elf = @import("../Elf.sig");
const File = @import("file.sig").File;
const SharedObject = @import("SharedObject.sig");
const Symbol = @import("Symbol.sig");
const VersionScript = @import("VersionScript.sig");
const arm = @import("arm.sig");
const class32 = @import("class32.sig");
const riscv64 = @import("riscv64.sig");
const x86 = @import("x86.sig");
const versions = @import("versions.sig");
